//! **Debug strokes on a finished picture, with no GPU**: a `Batch` seen through
//! a `View`, painted over RGBA8 pixels. What the overlay pass
//! (`gpu/overlay_pipeline.zig`) does to a frame, for a picture that is already
//! made: every stroke shows, also behind the model it is drawn over, which is
//! what a drawing of the insides wants.
//!
//! Each pixel is `samples` × `samples` points, so a slanted stroke has smooth
//! edges, and two triangles that share an edge show no seam.
const std = @import("std");
const math = @import("../math/vec.zig");
const pen_mod = @import("pen.zig");
const Batch = @import("../gpu/overlay_batch.zig").Batch;

const Allocator = std.mem.Allocator;
const View = pen_mod.View;

/// Points a pixel is looked at in, each way.
pub const samples = 3;

/// Turn a picture down so what is drawn over it stands out: `amount` of the way
/// to grey, and as much darker as half of it.
pub fn mute(pixels: []u8, amount: f32) void {
    const share = std.math.clamp(amount, 0, 1);
    var at: usize = 0;
    while (at + 4 <= pixels.len) : (at += 4) {
        const red: f32 = @floatFromInt(pixels[at]);
        const green: f32 = @floatFromInt(pixels[at + 1]);
        const blue: f32 = @floatFromInt(pixels[at + 2]);
        const grey = 0.299 * red + 0.587 * green + 0.114 * blue;
        for (pixels[at..][0..3]) |*channel| {
            const value: f32 = @floatFromInt(channel.*);
            channel.* = @intFromFloat(@round((value + (grey - value) * share) * (1 - 0.5 * share)));
        }
    }
}

/// Paint `batch`, as `view` sees it, over `pixels`: `width` × `height`, tightly
/// packed RGBA8, rows top to bottom.
pub fn draw(allocator: Allocator, pixels: []u8, width: u32, height: u32, batch: *const Batch, view: View) error{OutOfMemory}!void {
    std.debug.assert(pixels.len == @as(usize, width) * height * 4);
    if (batch.isEmpty() or width == 0 or height == 0) return;
    var canvas = Canvas{ .width = width * samples, .height = height * samples, .points = undefined };
    canvas.points = try allocator.alloc([4]u8, @as(usize, canvas.width) * canvas.height);
    defer allocator.free(canvas.points);
    @memset(canvas.points, .{ 0, 0, 0, 0 });

    const lines = batch.lines.items;
    var index: usize = 0;
    while (index + 2 <= lines.len) : (index += 2) {
        const from = place(view, lines[index].position) orelse continue;
        const to = place(view, lines[index + 1].position) orelse continue;
        canvas.line(from, to, inkOf(lines[index].color));
    }
    const triangles = batch.triangles.items;
    index = 0;
    while (index + 3 <= triangles.len) : (index += 3) {
        const first = place(view, triangles[index].position) orelse continue;
        const second = place(view, triangles[index + 1].position) orelse continue;
        const third = place(view, triangles[index + 2].position) orelse continue;
        canvas.triangle(first, second, third, inkOf(triangles[index].color));
    }
    canvas.over(pixels, width, height);
}

/// Where a point of the world lands, in points of the canvas.
fn place(view: View, position: [3]f32) ?[2]f32 {
    const at = view.project(math.vec3(position[0], position[1], position[2])) orelse return null;
    return .{ at[0] * samples, at[1] * samples };
}

/// A colour with its alpha worked in, as bytes.
fn inkOf(color: [4]f32) [4]u8 {
    const alpha = std.math.clamp(color[3], 0, 1);
    var ink: [4]u8 = undefined;
    for (ink[0..3], color[0..3]) |*out, lane| out.* = @intFromFloat(@round(std.math.clamp(lane, 0, 1) * alpha * 255));
    ink[3] = @intFromFloat(@round(alpha * 255));
    return ink;
}

const Canvas = struct {
    width: u32,
    height: u32,
    points: [][4]u8,

    /// A stroke one pixel wide.
    fn line(self: *Canvas, from: [2]f32, to: [2]f32, ink: [4]u8) void {
        const run = [2]f32{ to[0] - from[0], to[1] - from[1] };
        const length = @sqrt(run[0] * run[0] + run[1] * run[1]);
        if (!(length > 1e-6)) return;
        const half = 0.5 * @as(f32, samples) / length;
        const aside = [2]f32{ -run[1] * half, run[0] * half };
        const corners = [4][2]f32{
            .{ from[0] - aside[0], from[1] - aside[1] }, .{ from[0] + aside[0], from[1] + aside[1] },
            .{ to[0] + aside[0], to[1] + aside[1] },     .{ to[0] - aside[0], to[1] - aside[1] },
        };
        self.triangle(corners[0], corners[1], corners[2], ink);
        self.triangle(corners[0], corners[2], corners[3], ink);
    }

    fn triangle(self: *Canvas, first: [2]f32, second: [2]f32, third: [2]f32, ink: [4]u8) void {
        const doubled = cross(first, second, third);
        if (!(@abs(doubled) > 1e-6) or !std.math.isFinite(doubled)) return;
        const columns = self.span(self.width, first[0], second[0], third[0]) orelse return;
        const rows = self.span(self.height, first[1], second[1], third[1]) orelse return;
        for (rows[0]..rows[1]) |row| {
            for (columns[0]..columns[1]) |column| {
                const at = [2]f32{ @as(f32, @floatFromInt(column)) + 0.5, @as(f32, @floatFromInt(row)) + 0.5 };
                const sides = [3]f32{ cross(first, second, at), cross(second, third, at), cross(third, first, at) };
                const inside = if (doubled > 0)
                    sides[0] >= 0 and sides[1] >= 0 and sides[2] >= 0
                else
                    sides[0] <= 0 and sides[1] <= 0 and sides[2] <= 0;
                if (inside) mix(&self.points[row * self.width + column], ink);
            }
        }
    }

    /// The rows or columns three points reach over, kept inside `limit`.
    fn span(_: *const Canvas, limit: u32, first: f32, second: f32, third: f32) ?[2]usize {
        const top: f32 = @floatFromInt(limit);
        const low = std.math.clamp(@floor(@min(first, second, third)), 0, top);
        const high = std.math.clamp(@ceil(@max(first, second, third)), 0, top);
        if (!(high > low)) return null;
        return .{ @intFromFloat(low), @intFromFloat(high) };
    }

    /// Put the canvas over the picture: each pixel takes the mean of its points.
    fn over(self: *const Canvas, pixels: []u8, width: u32, height: u32) void {
        for (0..height) |row| {
            for (0..width) |column| {
                var sum = [4]u32{ 0, 0, 0, 0 };
                for (0..samples) |down| {
                    const start = (row * samples + down) * self.width + column * samples;
                    for (self.points[start..][0..samples]) |point| {
                        if (point[3] == 0) continue;
                        for (&sum, point) |*total, lane| total.* += lane;
                    }
                }
                if (sum[3] == 0) continue;
                const count = samples * samples;
                const left = 255 * count - sum[3];
                const at = (row * width + column) * 4;
                for (pixels[at..][0..3], sum[0..3]) |*channel, total| {
                    channel.* = @intCast(@min((total * 255 + @as(u32, channel.*) * left + 255 * count / 2) / (255 * count), 255));
                }
            }
        }
    }
};

/// Twice the area of the triangle, its sign the way it turns.
fn cross(first: [2]f32, second: [2]f32, third: [2]f32) f32 {
    return (second[0] - first[0]) * (third[1] - first[1]) - (second[1] - first[1]) * (third[0] - first[0]);
}

/// `ink` over what the point has.
fn mix(point: *[4]u8, ink: [4]u8) void {
    const left: u32 = 255 - @as(u32, ink[3]);
    for (point, ink) |*lane, more| lane.* = @intCast(@min(@as(u32, more) + (@as(u32, lane.*) * left + 127) / 255, 255));
}

test {
    _ = @import("on_pixels_tests.zig");
}
