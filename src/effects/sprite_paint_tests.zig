//! The built-in pictures: each one there, clear at its edges, and on one sheet
//! for whoever wants to look at them.
const std = @import("std");
const sprite_paint = @import("sprite_paint.zig");
const sprites = @import("sprites.zig");
const look_at = @import("look_at.zig");

const testing = std.testing;
const side = sprite_paint.side;

fn alphaAt(pixels: []const u8, x: usize, y: usize) u8 {
    return pixels[(y * side + x) * 4 + 3];
}

test "effects: every built-in picture is painted, and none is cut off at its edge" {
    const across = 6;
    const singles = blk: {
        var count: usize = 0;
        for (&sprites.all) |*facts| count += @intFromBool(facts.columns < 8);
        break :blk count;
    };
    const down = (singles + across - 1) / across;
    const width = across * side;
    const sheet = try testing.allocator.alloc(u8, width * down * side * 4);
    defer testing.allocator.free(sheet);
    for (0..down * side) |row| for (0..width) |column| {
        const light = (row / side + column / side) % 2 == 0;
        sheet[(row * width + column) * 4 ..][0..4].* = if (light) .{ 70, 74, 84, 255 } else .{ 52, 55, 64, 255 };
    };
    defer look_at.save(testing.allocator, "pictures", sheet, width, @intCast(down * side));
    var number: usize = 0;
    var cut_off: usize = 0;
    for (&sprites.all) |*facts| {
        if (facts.columns == 8) continue;
        var painted = try sprite_paint.paint(testing.allocator, facts, .plain);
        defer painted.deinit(testing.allocator);
        const pixels = painted.layers[0].?;
        look_at.lay(sheet, width, pixels, side, number % across * side, number / across * side, .{ 1, 1, 1 });
        number += 1;
        try testing.expectEqual(@as(usize, side * side * 4), pixels.len);
        try testing.expectEqual(facts.shaped, painted.layers[1] != null);
        var most: u8 = 0;
        for (0..side * side) |pixel| most = @max(most, pixels[pixel * 4 + 3]);
        try testing.expect(most > 150);
        var at_edge: u8 = 0;
        for (0..side) |along| {
            // A beam and a ribbon run on past their ends.
            if (facts.use != .strip) at_edge = @max(at_edge, @max(alphaAt(pixels, 0, along), alphaAt(pixels, side - 1, along)));
            at_edge = @max(at_edge, @max(alphaAt(pixels, along, 0), alphaAt(pixels, along, side - 1)));
        }
        if (at_edge >= 12) {
            std.debug.print("the picture {s} is {d} of 255 solid at its edge\n", .{ facts.name, at_edge });
            cut_off += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), cut_off);
}

test "effects: a beam's picture goes on where it ends" {
    var painted = try sprite_paint.paint(testing.allocator, sprites.factsOf("beam").?, .plain);
    defer painted.deinit(testing.allocator);
    const pixels = painted.layers[0].?;
    for (0..side) |row| {
        const first: i32 = alphaAt(pixels, 0, row);
        const last: i32 = alphaAt(pixels, side - 1, row);
        try testing.expect(@abs(first - last) < 12);
    }
}

/// The widest step between two shades next to each other in the picture's
/// faintest 3 %, and how many shades there are.
fn faintest(name: []const u8, opacity: sprite_paint.Opacity) !struct { shades: usize, widest: f32 } {
    var painted = try sprite_paint.paint(testing.allocator, sprites.factsOf(name).?, opacity);
    defer painted.deinit(testing.allocator);
    var used: [256]bool = @splat(false);
    for (0..side * side) |pixel| used[painted.layers[0].?[pixel * 4 + 3]] = true;
    var shades: usize = 0;
    var widest: f32 = 0;
    var before: f32 = 0;
    for (used, 0..) |is_used, byte| {
        if (!is_used) continue;
        const share = @as(f32, @floatFromInt(byte)) / 255;
        const solid = if (opacity == .fine) share * share else share;
        if (solid > 0.03) break;
        shades += 1;
        widest = @max(widest, solid - before);
        before = solid;
    }
    return .{ .shades = shades, .widest = widest };
}

test "effects: a bright light's faint edge has no rings" {
    for ([_][]const u8{ "soft", "glow", "flare", "star", "wave" }) |name| {
        errdefer std.debug.print("the picture is {s}\n", .{name});
        // At `glow` 12 a step of 255 is a twentieth of white.
        const plain = try faintest(name, .plain);
        try testing.expect(12 * plain.widest > 0.04);
        const fine = try faintest(name, .fine);
        try testing.expect(fine.shades > 30);
        try testing.expect(12 * fine.widest < 0.02);
    }
}
