//! A thumbnail drawn in a real frame through the GPU, read back, measured:
//! the picture covers exactly the slot's physical pixels and a fine pattern
//! keeps its ink at 175 %.
const std = @import("std");
const dvui = @import("dvui");
const thumbnail = @import("thumbnail.zig");
const png = @import("../image/png.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");

const allocator = std.testing.allocator;

/// Opaque black with an opaque white one-pixel vertical line at every x
/// where `x % period == phase`, as PNG bytes.
fn hairlinePng(width: u32, height: u32, period: u32, phase: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    for (0..height) |row| {
        for (0..width) |column| {
            const value: u8 = if (column % period == phase) 255 else 0;
            pixels[(row * width + column) * 4 ..][0..4].* = .{ value, value, value, 255 };
        }
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

/// One frame: the thumbnail at `origin` (logical) in a `slot`.
const Body = struct {
    bytes: []const u8,
    slot: dvui.Size,
    origin: dvui.Point,

    pub fn draw(self: *Body) void {
        _ = thumbnail.draw(@src(), self.bytes, self.slot, .{
            .rect = .{ .x = self.origin.x, .y = self.origin.y, .w = self.slot.w, .h = self.slot.h },
        });
    }
};

fn readWindow(harness: *harness_mod.Harness) ![]u8 {
    return headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
}

test "a thumbnail of hairlines keeps every line's ink at 175 %: shrunk once, drawn one texel per pixel" {
    // The /assets row: a 128 x 96 thumbnail in a 48 x 36 slot, which is
    // 84 x 63 physical pixels at 1.75. Thirty-two white lines, every fourth
    // column: each should leave 84/128 of a pixel of ink per row, wherever
    // it falls.
    const bytes = try hairlinePng(128, 96, 4, 1);
    defer allocator.free(bytes);
    var harness = try harness_mod.openShared(allocator, 160, 120);
    defer harness.deinit();
    harness.scale = 1.75;
    var body: Body = .{ .bytes = bytes, .slot = .{ .w = 48, .h = 36 }, .origin = .{ .x = 8, .y = 8 } };
    try harness.settle(&body, 2);

    const pixels = try readWindow(&harness);
    defer allocator.free(pixels);
    const left: usize = 14; // 8 logical at 1.75
    const top: usize = 14;
    const ratio: f32 = 128.0 / 84.0;
    var lightest: f32 = std.math.floatMax(f32);
    var heaviest: f32 = 0;
    for (0..32) |line| {
        // the line's own drawn columns, and one either side for a sampler
        // that spreads it
        const centre = (@as(f32, @floatFromInt(4 * line + 1)) + 0.5) / ratio;
        const first: usize = @intFromFloat(@max(0, @floor(centre) - 1));
        var ink: f32 = 0;
        for (first..@min(84, first + 3)) |column| {
            // the middle row of the picture
            const index = ((top + 31) * harness.width + left + column) * 4;
            ink += @as(f32, @floatFromInt(pixels[index])) / 255.0;
        }
        const share = ink * ratio;
        lightest = @min(lightest, share);
        heaviest = @max(heaviest, share);
    }
    errdefer std.debug.print("the thumbnail's hairlines carry {d} to {d} of their ink\n", .{ lightest, heaviest });
    try std.testing.expect(lightest >= 0.95);
    try std.testing.expect(heaviest <= 1.05);
}

test "a thumbnail covers exactly its slot's physical pixels at every scale" {
    // An opaque picture the slot's shape, read back: every pixel of the slot
    // is drawn, none outside it, whatever the scale.
    const bytes = try hairlinePng(128, 96, 1, 0); // all white
    defer allocator.free(bytes);
    for ([_]f32{ 1.0, 1.5, 1.75, 2.0 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 160, 120);
        defer harness.deinit();
        harness.scale = scale;
        var body: Body = .{ .bytes = bytes, .slot = .{ .w = 48, .h = 36 }, .origin = .{ .x = 8, .y = 8 } };
        try harness.settle(&body, 2);
        const pixels = try readWindow(&harness);
        defer allocator.free(pixels);
        const left: usize = @intFromFloat(@round(8 * scale));
        const width: usize = @intFromFloat(@round(48 * scale));
        const height: usize = @intFromFloat(@round(36 * scale));
        for (0..harness.height) |row| {
            for (0..harness.width) |column| {
                const inside = column >= left and column < left + width and row >= left and row < left + height;
                const value = pixels[(row * harness.width + column) * 4];
                errdefer std.debug.print("scale {d}: pixel ({d}, {d}) is {d}, {s} the slot\n", .{ scale, column, row, value, if (inside) "inside" else "outside" });
                try std.testing.expect(if (inside) value >= 250 else value <= 5);
            }
        }
    }
}
