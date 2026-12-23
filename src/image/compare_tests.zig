//! `compare`: what two GPUs may differ by, and everything that must still fail.
//! The pictures here are drawn by a small supersampling rasteriser, so a line
//! can sit a fraction of a pixel to one side, which is what another GPU does.
const std = @import("std");
const compare_mod = @import("compare.zig");

const Picture = compare_mod.Picture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const width: u32 = 96;
const height: u32 = 64;

/// A grey canvas that blends rectangles by how much of each pixel they cover.
const Canvas = struct {
    pixels: [width * height * 4]u8,

    fn init(shade: u8) Canvas {
        var canvas: Canvas = .{ .pixels = undefined };
        for (0..width * height) |index| canvas.pixels[index * 4 ..][0..4].* = .{ shade, shade, shade, 255 };
        return canvas;
    }

    fn picture(self: *const Canvas) Picture {
        return .{ .pixels = &self.pixels, .width = width, .height = height };
    }

    fn covered(start: f32, end: f32, pixel: usize) f32 {
        const at: f32 = @floatFromInt(pixel);
        return std.math.clamp(@min(end, at + 1) - @max(start, at), 0, 1);
    }

    fn rect(self: *Canvas, x: f32, y: f32, w: f32, h: f32, colour: [3]u8, alpha: f32) void {
        for (0..height) |row| {
            for (0..width) |column| {
                const share = covered(x, x + w, column) * covered(y, y + h, row) * alpha;
                if (share == 0) continue;
                const texel = self.pixels[(row * width + column) * 4 ..][0..4];
                for (texel[0..3], colour) |*value, wanted| {
                    const mixed = @as(f32, @floatFromInt(value.*)) * (1 - share) + @as(f32, @floatFromInt(wanted)) * share;
                    value.* = @intFromFloat(@round(mixed));
                }
            }
        }
    }

    /// A word in strokes 1.6 pixels wide, the way 13 px text lands.
    fn word(self: *Canvas, x: f32, y: f32) void {
        for (0..6) |index| {
            const left = x + @as(f32, @floatFromInt(index)) * 5.3;
            self.rect(left, y, 1.6, 9, .{ 230, 230, 230 }, 1);
            self.rect(left, y + 4.2, 4, 1.4, .{ 230, 230, 230 }, 1);
        }
    }

    /// A dark panel with a title, two rows and a button: what a sheet is.
    fn panel(offset: f32) Canvas {
        var canvas = init(20);
        canvas.rect(0, 14, width, 1, .{ 46, 46, 46 }, 1);
        canvas.word(6 + offset, 3);
        canvas.word(6, 20);
        canvas.word(6, 34);
        canvas.rect(50.4, 46.3, 36, 12, .{ 122, 188, 251 }, 1);
        return canvas;
    }
};

fn standard(left: *const Canvas, right: *const Canvas) compare_mod.Difference {
    return compare_mod.compare(left.picture(), right.picture(), compare_mod.standard);
}

test "the same picture is the same, at the exact tolerance too, and one step is not" {
    const one = Canvas.panel(0);
    var other = one;
    try expect(compare_mod.compare(one.picture(), other.picture(), .exact).ok);
    other.pixels[40] += 1;
    const difference = compare_mod.compare(one.picture(), other.picture(), .exact);
    try expect(!difference.ok);
    try std.testing.expectEqual(@as(usize, 1), difference.past);
    try std.testing.expectEqual(@as(u32, 10), difference.left);
    try std.testing.expectEqual(@as(u32, 0), difference.top);
    // …and one step is nothing between two GPUs.
    try expect(standard(&one, &other).ok);
}

test "another GPU's rounding passes: every channel a few steps off" {
    const one = Canvas.panel(0);
    var other = one;
    var random = std.Random.DefaultPrng.init(7);
    for (&other.pixels, 0..) |*value, index| {
        if (index % 4 == 3) continue;
        value.* = @intCast(std.math.clamp(@as(i16, value.*) + random.random().intRangeAtMost(i16, -6, 6), 0, 255));
    }
    const difference = standard(&one, &other);
    try expect(difference.differing > width * height / 2);
    try expect(difference.ok);
}

test "another GPU's antialiasing passes: an edge a fifth of a pixel to one side" {
    var one = Canvas.init(20);
    var other = one;
    one.word(6, 20);
    other.word(6.2, 20);
    const difference = standard(&one, &other);
    // The edge pixels are well past what a flat colour may differ by…
    try expect(difference.worst > 30);
    // …and this is still the same word in the same place.
    try expect(difference.ok);
}

test "text moved by one pixel fails" {
    const one = Canvas.panel(0);
    const moved = Canvas.panel(1);
    const difference = standard(&one, &moved);
    try expect(!difference.ok);
    // Down as well as across.
    var lower = Canvas.init(20);
    var higher = lower;
    higher.word(6, 20);
    lower.word(6, 21);
    try expect(!standard(&higher, &lower).ok);
}

test "one button of another colour fails, a faint one too" {
    const one = Canvas.panel(0);
    var other = one;
    other.rect(50.4, 46.3, 36, 12, .{ 122, 251, 188 }, 1);
    try expect(!standard(&one, &other).ok);
    // A ghost button's hover fill: a dozen steps over the surface.
    var rest = Canvas.init(20);
    var hover = rest;
    rest.word(10, 20);
    hover.rect(6, 16, 40, 16, .{ 32, 32, 32 }, 1);
    hover.word(10, 20);
    try expect(!standard(&rest, &hover).ok);
}

test "a missing shadow fails, however soft" {
    var with = Canvas.init(120);
    const without = with;
    // A blurred shadow: thirty faint layers, each half a pixel larger.
    for (0..30) |index| {
        const grow = @as(f32, @floatFromInt(index)) * 0.5;
        with.rect(40 - grow, 30 - grow, 12 + 2 * grow, 6 + 2 * grow, .{ 0, 0, 0 }, 0.012);
    }
    const difference = standard(&without, &with);
    try expect(difference.worst < 50);
    try expect(!difference.ok);
}

test "a missing row and a missing hairline fail" {
    const one = Canvas.panel(0);
    var other = one;
    other.rect(0, 33, width, 12, .{ 20, 20, 20 }, 1);
    try expect(!standard(&one, &other).ok);
    var bare = one;
    bare.rect(0, 14, width, 1, .{ 20, 20, 20 }, 1);
    const difference = standard(&one, &bare);
    try std.testing.expectEqual(@as(usize, width), difference.past);
    try expect(!difference.ok);
    // A row that comes in where there was none, the other way round.
    try expect(!standard(&other, &one).ok);
}

/// A dark window with a panel whose left rim is one pixel wide and fades from
/// nothing to `strength` steps over the surface, down the middle third.
fn rimmed(pixels: []u8, side: usize, at: usize, strength: usize) void {
    for (0..side * side) |index| pixels[index * 4 ..][0..4].* = .{ 24, 24, 24, 255 };
    const rows = side / 3;
    for (0..rows) |row| {
        const shade: u8 = @intCast(24 + row * strength / rows);
        pixels[((rows + row) * side + at) * 4 ..][0..4].* = .{ shade, shade, shade, 255 };
    }
}

test "a line one pixel wide may come out stronger, and one that is gone, one pixel over or new all round a button fails" {
    const side = 512;
    const recorded = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(recorded);
    const drawn = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(drawn);
    const one: Picture = .{ .pixels = recorded, .width = side, .height = side };
    const other: Picture = .{ .pixels = drawn, .width = side, .height = side };

    // What the Mac's blur does to the rim of a glass panel: twice as strong.
    rimmed(recorded, side, 100, 40);
    rimmed(drawn, side, 100, 84);
    const rim = compare_mod.compare(one, other, compare_mod.standard);
    try expect(rim.worst > 40);
    try expect(rim.ok);
    try expect(compare_mod.compare(other, one, compare_mod.standard).ok);

    // Gone, and one pixel over, at the strength it really had.
    rimmed(drawn, side, 100, 0);
    try expect(!compare_mod.compare(one, other, compare_mod.standard).ok);
    rimmed(drawn, side, 101, 40);
    try expect(!compare_mod.compare(one, other, compare_mod.standard).ok);

    // The border of a button in a stronger grey: more lines than a GPU moves.
    rimmed(recorded, side, 100, 0);
    rimmed(drawn, side, 100, 0);
    for ([_][]u8{ recorded, drawn }, [_]u8{ 50, 80 }) |pixels, shade| {
        for (200..320) |x| {
            for ([_]usize{ 300, 340 }) |y| pixels[(y * side + x) * 4 ..][0..3].* = @splat(shade);
        }
        for (300..341) |y| {
            for ([_]usize{ 200, 319 }) |x| pixels[(y * side + x) * 4 ..][0..3].* = @splat(shade);
        }
    }
    const border = compare_mod.compare(one, other, compare_mod.standard);
    try expect(border.worst == 30);
    try expect(!border.ok);
}

test "a stray pixel passes, a speck does not, and a small picture has none to spare" {
    const one = Canvas.init(20);
    var other = one;
    const allowed = compare_mod.standard.strayPixels(width * height);
    try std.testing.expectEqual(@as(usize, 1), allowed);
    try std.testing.expectEqual(@as(usize, 16), compare_mod.standard.strayPixels(2450 * 1505));
    try std.testing.expectEqual(@as(usize, 0), compare_mod.standard.strayPixels(4 * 4));
    other.pixels[400] = 220;
    try expect(standard(&one, &other).ok);
    other.pixels[440] = 220;
    try expect(!standard(&one, &other).ok);
}

test "a marker of a few pixels that is gone from a large picture fails, a corner pixel that stands alone does not" {
    const side = 512;
    const recorded = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(recorded);
    for (0..side * side) |index| recorded[index * 4 ..][0..4].* = .{ 40, 40, 40, 255 };
    const drawn = try allocator.dupe(u8, recorded);
    defer allocator.free(drawn);
    const one: Picture = .{ .pixels = recorded, .width = side, .height = side };
    const other: Picture = .{ .pixels = drawn, .width = side, .height = side };
    try expect(compare_mod.standard.strayPixels(side * side) >= 9);

    // One pixel, as far off as a silhouette's corner can be.
    recorded[(100 * side + 100) * 4] = 150;
    const corner = compare_mod.compare(one, other, compare_mod.standard);
    try std.testing.expectEqual(@as(usize, 1), corner.past);
    try expect(corner.ok);

    // Two side by side are something, and so are nine.
    recorded[(100 * side + 101) * 4] = 150;
    try expect(!compare_mod.compare(one, other, compare_mod.standard).ok);
    for (99..102) |y| {
        for (99..102) |x| recorded[(y * side + x) * 4] = 150;
    }
    const marker = compare_mod.compare(one, other, compare_mod.standard);
    try std.testing.expectEqual(@as(usize, 9), marker.past);
    try expect(!marker.ok);
}

test "one GPU drawing a scene again may miss a few pixels by a little, and never a whole surface by a step" {
    const side = 256;
    const first = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(first);
    @memset(first, 120);
    const again = try allocator.dupe(u8, first);
    defer allocator.free(again);
    try std.testing.expectEqual(@as(usize, 0), compare_mod.compareRedraw(first, again).differing);

    // What an M5 does: some pixels of an edge, up to twelve steps.
    for (0..50) |index| again[(index * 1009 % (side * side)) * 4 + 1] = 132;
    const redraw = compare_mod.compareRedraw(first, again);
    try std.testing.expectEqual(@as(usize, 50), redraw.differing);
    try std.testing.expectEqual(@as(u8, 12), redraw.worst);
    try expect(redraw.same());

    // One pixel that is something else.
    again[400] = 160;
    try expect(!compare_mod.compareRedraw(first, again).same());
    // Which no picture is let off, however noisy its GPU is.
    try expect(redraw.near());
    try expect(!compare_mod.compareRedraw(first, again).near());

    // An effect that should be off and tints the whole picture by one step,
    // which two GPUs may differ by.
    for (again) |*value| value.* = 121;
    const tinted = compare_mod.compareRedraw(first, again);
    try expect(!tinted.same() and !tinted.near());
    try expect(compare_mod.compare(.{ .pixels = first, .width = side, .height = side }, .{ .pixels = again, .width = side, .height = side }, compare_mod.standard).ok);
}

test "of a film on a GPU that does not repeat itself many pixels may be off by a trace, and no surface" {
    const wide = 160;
    const first = try allocator.alloc(u8, wide * 120 * 4);
    defer allocator.free(first);
    @memset(first, 120);
    const again = try allocator.dupe(u8, first);
    defer allocator.free(again);

    // A stray pixel some frames later: many, and faint.
    for (0..300) |index| again[index * 61 * 4] = 122;
    const history = compare_mod.compareRedraw(first, again);
    try std.testing.expectEqual(@as(usize, 300), history.faint);
    try expect(history.near() and !history.same());
    // As many by a step more are something.
    for (0..97) |index| again[index * 61 * 4] = 123;
    try expect(!compare_mod.compareRedraw(first, again).near());

    // A small thing in another shade, however faint.
    @memcpy(again, first);
    for (40..64) |y| {
        for (40..60) |x| again[(y * wide + x) * 4] = 121;
    }
    try expect(!compare_mod.compareRedraw(first, again).near());
}

test "two sizes are never the same picture, and neither is a buffer of the wrong length" {
    const one = Canvas.init(20);
    const difference = compare_mod.compare(one.picture(), .{ .pixels = one.pixels[0 .. 32 * 32 * 4], .width = 32, .height = 32 }, compare_mod.standard);
    try expect(!difference.ok and difference.size_mismatch);
    try expect(compare_mod.compare(one.picture(), .{ .pixels = one.pixels[0..16], .width = width, .height = height }, compare_mod.standard).size_mismatch);
}

test "the painted difference is red exactly where the tolerance is passed" {
    const one = Canvas.panel(0);
    var other = one;
    other.rect(50.4, 46.3, 36, 12, .{ 251, 122, 188 }, 1);
    const difference = standard(&one, &other);
    const painted = try compare_mod.paint(allocator, one.picture(), other.picture(), compare_mod.standard);
    defer allocator.free(painted);
    var red: usize = 0;
    for (0..width * height) |index| {
        if (std.mem.eql(u8, painted[index * 4 ..][0..4], &.{ 255, 0, 0, 255 })) red += 1;
    }
    try std.testing.expectEqual(difference.past, red);
}

test "one pixel off is found wherever it sits: at either edge of a run of sixteen, and in a row's ragged tail" {
    const wide: u32 = 50; // three runs of sixteen pixels, then two
    const tall: u32 = 3;
    var base: [wide * tall * 4]u8 = undefined;
    for (&base, 0..) |*byte, index| byte.* = @intCast(index % 97);
    const same = compare_mod.compare(.{ .pixels = &base, .width = wide, .height = tall }, .{ .pixels = &base, .width = wide, .height = tall }, compare_mod.standard);
    try std.testing.expectEqual(0, same.differing);
    for ([_]u32{ 0, 15, 16, 31, 47, 48, 49 }) |column| {
        var changed = base;
        changed[(wide + column) * 4 + 2] += 40;
        const difference = compare_mod.compare(.{ .pixels = &base, .width = wide, .height = tall }, .{ .pixels = &changed, .width = wide, .height = tall }, compare_mod.standard);
        try std.testing.expectEqual(1, difference.differing);
        try std.testing.expectEqual(40, difference.worst);
        try std.testing.expectEqual(column, difference.worst_x);
        try std.testing.expectEqual(1, difference.worst_y);
        try std.testing.expectEqual(40, difference.sum);
    }
}
