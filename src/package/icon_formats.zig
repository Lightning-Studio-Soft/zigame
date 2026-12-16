//! Portable icon containers with PNG payloads. ICO uses little-endian directory
//! entries; ICNS uses big-endian family/element lengths including their headers.
//! See docs/PACKAGING.md for format references and platform verification.
const std = @import("std");
const png = @import("../image/png.zig");
const allocator_error = error{ OutOfMemory, InvalidImage };

pub const ico_sizes = [_]u32{ 16, 24, 32, 48, 64, 128, 256 };
pub const icns_sizes = [_]u32{ 16, 32, 64, 128, 256, 512, 1024 };
pub const icns_types = [_][4]u8{ "icp4".*, "icp5".*, "icp6".*, "ic07".*, "ic08".*, "ic09".*, "ic10".* };

pub fn ico(allocator: std.mem.Allocator, source: png.Image) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.resize(allocator, 6 + 16 * ico_sizes.len);
    @memset(out.items, 0);
    std.mem.writeInt(u16, out.items[2..4], 1, .little);
    std.mem.writeInt(u16, out.items[4..6], ico_sizes.len, .little);
    for (ico_sizes, 0..) |size, index| {
        const data = try pngAt(allocator, source, size);
        defer allocator.free(data);
        const offset = out.items.len;
        try out.appendSlice(allocator, data);
        const entry = out.items[6 + 16 * index ..][0..16];
        entry[0] = if (size == 256) 0 else @intCast(size);
        entry[1] = entry[0];
        std.mem.writeInt(u16, entry[4..6], 1, .little);
        std.mem.writeInt(u16, entry[6..8], 32, .little);
        std.mem.writeInt(u32, entry[8..12], @intCast(data.len), .little);
        std.mem.writeInt(u32, entry[12..16], @intCast(offset), .little);
    }
    return out.toOwnedSlice(allocator);
}

pub fn icns(allocator: std.mem.Allocator, source: png.Image) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "icns\x00\x00\x00\x00");
    for (icns_sizes, icns_types) |size, kind| {
        const data = try pngAt(allocator, source, size);
        defer allocator.free(data);
        try out.appendSlice(allocator, &kind);
        const length = std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(data.len + 8)));
        try out.appendSlice(allocator, &length);
        try out.appendSlice(allocator, data);
    }
    std.mem.writeInt(u32, out.items[4..8], @intCast(out.items.len), .big);
    return out.toOwnedSlice(allocator);
}

pub fn pngAt(allocator: std.mem.Allocator, source: png.Image, size: u32) ![]u8 {
    var scaled = try resize(allocator, source, size);
    defer scaled.deinit(allocator);
    return png.encodeRgba(allocator, size, size, scaled.rgba);
}

/// Area filtering when shrinking preserves thin artwork. Bilinear enlargement
/// and area filtering both blend premultiplied colors, so invisible RGB cannot
/// form a colored fringe around an opaque edge.
pub fn resize(allocator: std.mem.Allocator, source: png.Image, size: u32) allocator_error!png.Image {
    if (size == 0 or size > 4096 or source.width == 0 or source.width > 4096 or
        source.width != source.height or source.rgba.len != @as(usize, source.width) * source.height * 4) return error.InvalidImage;
    if (size == source.width) return .{ .width = size, .height = size, .rgba = try allocator.dupe(u8, source.rgba) };
    const output = try allocator.alloc(u8, @as(usize, size) * size * 4);
    const ratio: f64 = @as(f64, @floatFromInt(source.width)) / @as(f64, @floatFromInt(size));
    for (0..size) |y| {
        for (0..size) |x| {
            var blend: Blend = .{};
            if (size < source.width) {
                const left = @as(f64, @floatFromInt(x)) * ratio;
                const top = @as(f64, @floatFromInt(y)) * ratio;
                const right = @as(f64, @floatFromInt(x + 1)) * ratio;
                const bottom = @as(f64, @floatFromInt(y + 1)) * ratio;
                const x0: usize = @intFromFloat(@floor(left));
                const y0: usize = @intFromFloat(@floor(top));
                const x1: usize = @min(source.width, @as(usize, @intFromFloat(@ceil(right))));
                const y1: usize = @min(source.height, @as(usize, @intFromFloat(@ceil(bottom))));
                for (y0..y1) |sy| {
                    const overlap_y = @min(bottom, @as(f64, @floatFromInt(sy + 1))) - @max(top, @as(f64, @floatFromInt(sy)));
                    for (x0..x1) |sx| {
                        const overlap_x = @min(right, @as(f64, @floatFromInt(sx + 1))) - @max(left, @as(f64, @floatFromInt(sx)));
                        blend.add(source.rgba[(sy * source.width + sx) * 4 ..][0..4], overlap_x * overlap_y);
                    }
                }
            } else {
                const limit: f64 = @floatFromInt(source.width - 1);
                const px = std.math.clamp((@as(f64, @floatFromInt(x)) + 0.5) * ratio - 0.5, 0, limit);
                const py = std.math.clamp((@as(f64, @floatFromInt(y)) + 0.5) * ratio - 0.5, 0, limit);
                const x0: usize = @intFromFloat(@floor(px));
                const y0: usize = @intFromFloat(@floor(py));
                const x1 = @min(x0 + 1, source.width - 1);
                const y1 = @min(y0 + 1, source.height - 1);
                const fx = px - @floor(px);
                const fy = py - @floor(py);
                blend.add(source.rgba[(y0 * source.width + x0) * 4 ..][0..4], (1 - fx) * (1 - fy));
                blend.add(source.rgba[(y0 * source.width + x1) * 4 ..][0..4], fx * (1 - fy));
                blend.add(source.rgba[(y1 * source.width + x0) * 4 ..][0..4], (1 - fx) * fy);
                blend.add(source.rgba[(y1 * source.width + x1) * 4 ..][0..4], fx * fy);
            }
            @memcpy(output[(y * size + x) * 4 ..][0..4], &blend.pixel());
        }
    }
    return .{ .width = size, .height = size, .rgba = output };
}

const Blend = struct {
    weight: f64 = 0,
    alpha: f64 = 0,
    color: [3]f64 = @splat(0),

    fn add(self: *Blend, rgba: *const [4]u8, weight: f64) void {
        const alpha = @as(f64, @floatFromInt(rgba[3])) * weight;
        self.weight += weight;
        self.alpha += alpha;
        for (0..3) |channel| self.color[channel] += @as(f64, @floatFromInt(rgba[channel])) * alpha;
    }

    fn pixel(self: Blend) [4]u8 {
        var result: [4]u8 = @splat(0);
        if (self.weight > 0) result[3] = @intFromFloat(@round(std.math.clamp(self.alpha / self.weight, 0, 255)));
        if (self.alpha > 0) {
            for (0..3) |channel| result[channel] = @intFromFloat(@round(std.math.clamp(self.color[channel] / self.alpha, 0, 255)));
        }
        return result;
    }
};
