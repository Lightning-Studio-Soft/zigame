const std = @import("std");
const detail = @import("detail.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const sprites = @import("sprites.zig");
const sprite_paint = @import("sprite_paint.zig");

const testing = std.testing;
const allocator = testing.allocator;
const side = 128;

/// A picture whose lanes all are `shade` of the place, 0 to 1 across and down.
fn spareOf(shade: *const fn (across: f32, down: f32) f32) !u3 {
    const pixels = try allocator.alloc(u8, side * side * 4);
    for (0..side) |row| for (0..side) |column| {
        const value = shade((@as(f32, @floatFromInt(column)) + 0.5) / side, (@as(f32, @floatFromInt(row)) + 0.5) / side);
        @memset(pixels[(row * side + column) * 4 ..][0..4], @intFromFloat(255 * std.math.clamp(value, 0, 1)));
    };
    var chain = try mip_chain.build(allocator, pixels, side, side, .linear, true);
    defer chain.deinit(allocator);
    return detail.spare(&chain, detail.told_apart);
}

const shades = struct {
    fn dot(across: f32, down: f32) f32 {
        const away = 2 * std.math.hypot(across - 0.5, down - 0.5);
        return std.math.pow(f32, @max(1 - away, 0), 1.5);
    }

    fn lines(across: f32, down: f32) f32 {
        _ = down;
        return if (@mod(across * side, 4) < 2) 1 else 0;
    }

    fn flat(across: f32, down: f32) f32 {
        _ = .{ across, down };
        return 0.4;
    }
};

test "effects: a soft dot needs few pixels, fine lines need all of theirs" {
    try testing.expect(try spareOf(shades.dot) >= 2);
    try testing.expectEqual(@as(u3, 0), try spareOf(shades.lines));
    try testing.expectEqual(@as(u3, 4), try spareOf(shades.flat));
}

test "effects: of the built-in pictures, the soft ones can do with fewer pixels and the signs cannot" {
    var spares: std.StringHashMapUnmanaged(u3) = .empty;
    defer spares.deinit(allocator);
    for ([_][]const u8{ "soft", "glow", "dust", "rune", "circle", "flake" }) |name| {
        var painted = try sprite_paint.paint(allocator, sprites.factsOf(name).?, .plain);
        defer painted.deinit(allocator);
        const pixels = painted.layers[0].?;
        painted.layers[0] = null;
        var chain = try mip_chain.build(allocator, pixels, painted.side, painted.side, .linear, true);
        defer chain.deinit(allocator);
        try spares.put(allocator, name, detail.spare(&chain, detail.told_apart));
    }
    errdefer {
        var each = spares.iterator();
        while (each.next()) |one| std.debug.print("{s} {d}\n", .{ one.key_ptr.*, one.value_ptr.* });
    }
    try testing.expect(spares.get("soft").? >= 2);
    try testing.expect(spares.get("glow").? >= 1);
    for ([_][]const u8{ "rune", "circle", "flake" }) |name| try testing.expect(spares.get(name).? <= 1);
}
