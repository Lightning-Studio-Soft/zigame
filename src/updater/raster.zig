//! **The updater window's pixels**: an RGBA8 picture in CPU memory and the
//! few shapes the window draws into it (rounded rectangles, discs, rings, a
//! thick line for the tick, a glyph's coverage), each edge antialiased by its
//! distance to the pixel's centre. The window shows the picture through SDL's
//! software renderer and the tests write it to PNG, so it draws the same with
//! no GPU at all. Pure: no C, no allocation after `init`.
const std = @import("std");

/// A colour, straight (not premultiplied) alpha.
pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    /// The colour with its alpha scaled by `opacity` (0 to 1).
    pub fn fade(self: Rgba, opacity: f32) Rgba {
        var faded = self;
        faded.a = @intFromFloat(@round(@as(f32, @floatFromInt(self.a)) * std.math.clamp(opacity, 0, 1)));
        return faded;
    }
};

pub const Canvas = struct {
    width: u32,
    height: u32,
    /// `width * height * 4` bytes, rows top to bottom; always opaque.
    pixels: []u8,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!Canvas {
        const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 255);
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    pub fn deinit(self: *Canvas, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Paint every pixel `color` (its alpha ignored).
    pub fn clear(self: *Canvas, color: Rgba) void {
        var index: usize = 0;
        while (index < self.pixels.len) : (index += 4) {
            self.pixels[index] = color.r;
            self.pixels[index + 1] = color.g;
            self.pixels[index + 2] = color.b;
            self.pixels[index + 3] = 255;
        }
    }

    /// The colour at (`x`, `y`).
    pub fn at(self: *const Canvas, x: u32, y: u32) Rgba {
        const index = (@as(usize, y) * self.width + x) * 4;
        return .{ .r = self.pixels[index], .g = self.pixels[index + 1], .b = self.pixels[index + 2], .a = self.pixels[index + 3] };
    }

    /// Lay `color` over one pixel at `amount` (0 to 1); off the canvas is
    /// nothing.
    pub fn blend(self: *Canvas, x: i32, y: i32, color: Rgba, amount: f32) void {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return;
        const alpha = std.math.clamp(amount, 0, 1) * @as(f32, @floatFromInt(color.a)) / 255;
        if (alpha <= 0) return;
        const index = (@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))) * 4;
        inline for (.{ color.r, color.g, color.b }, 0..) |channel, offset| {
            const under: f32 = @floatFromInt(self.pixels[index + offset]);
            const over: f32 = @floatFromInt(channel);
            self.pixels[index + offset] = @intFromFloat(@round(under + (over - under) * alpha));
        }
    }

    /// A rectangle with round corners of `radius`, every length in pixels.
    pub fn roundRect(self: *Canvas, box: Box, radius: f32, color: Rgba) void {
        const corner = @min(radius, @min(box.w, box.h) / 2);
        var y = floorAt(box.y);
        while (y < ceilAt(box.y + box.h)) : (y += 1) {
            var x = floorAt(box.x);
            while (x < ceilAt(box.x + box.w)) : (x += 1) {
                const distance = roundRectDistance(box, corner, center(x), center(y));
                self.blend(x, y, color, 0.5 - distance);
            }
        }
    }

    /// The outline of a rounded rectangle, `thickness` wide, inside `box`.
    pub fn roundRectLine(self: *Canvas, box: Box, radius: f32, thickness: f32, color: Rgba) void {
        const corner = @min(radius, @min(box.w, box.h) / 2);
        const inner: Box = .{ .x = box.x + thickness, .y = box.y + thickness, .w = box.w - 2 * thickness, .h = box.h - 2 * thickness };
        const inner_corner = @max(0, corner - thickness);
        var y = floorAt(box.y);
        while (y < ceilAt(box.y + box.h)) : (y += 1) {
            var x = floorAt(box.x);
            while (x < ceilAt(box.x + box.w)) : (x += 1) {
                const outside = roundRectDistance(box, corner, center(x), center(y));
                const inside = if (inner.w > 0 and inner.h > 0) roundRectDistance(inner, inner_corner, center(x), center(y)) else 1;
                self.blend(x, y, color, @min(0.5 - outside, 0.5 + inside));
            }
        }
    }

    /// A filled circle.
    pub fn disc(self: *Canvas, cx: f32, cy: f32, radius: f32, color: Rgba) void {
        self.roundRect(.{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius }, radius, color);
    }

    /// A circle's outline, `thickness` wide, inside `radius`.
    pub fn ring(self: *Canvas, cx: f32, cy: f32, radius: f32, thickness: f32, color: Rgba) void {
        self.roundRectLine(.{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius }, radius, thickness, color);
    }

    /// A line from (`x0`, `y0`) to (`x1`, `y1`) with round ends, `thickness` wide.
    pub fn line(self: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, thickness: f32, color: Rgba) void {
        const half = thickness / 2;
        var y = floorAt(@min(y0, y1) - half);
        while (y < ceilAt(@max(y0, y1) + half)) : (y += 1) {
            var x = floorAt(@min(x0, x1) - half);
            while (x < ceilAt(@max(x0, x1) + half)) : (x += 1) {
                const distance = segmentDistance(center(x), center(y), x0, y0, x1, y1) - half;
                self.blend(x, y, color, 0.5 - distance);
            }
        }
    }

    /// A glyph's coverage (`rows` of `width` bytes, `pitch` apart) laid down in
    /// `color` with its top left at (`left`, `top`).
    pub fn coverage(self: *Canvas, left: i32, top: i32, cells: []const u8, width: usize, rows: usize, pitch: usize, color: Rgba) void {
        for (0..rows) |row| for (0..width) |column| {
            const value = cells[row * pitch + column];
            if (value == 0) continue;
            self.blend(left + @as(i32, @intCast(column)), top + @as(i32, @intCast(row)), color, @as(f32, @floatFromInt(value)) / 255);
        };
    }
};

/// A rectangle in pixels.
pub const Box = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Box, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x < self.x + self.w and y < self.y + self.h;
    }
};

fn center(pixel: i32) f32 {
    return @as(f32, @floatFromInt(pixel)) + 0.5;
}

fn floorAt(value: f32) i32 {
    return @intFromFloat(@floor(@max(-1e6, @min(1e6, value))));
}

fn ceilAt(value: f32) i32 {
    return @intFromFloat(@ceil(@max(-1e6, @min(1e6, value))));
}

/// The signed distance from (`px`, `py`) to the edge of a rounded rectangle:
/// negative inside.
fn roundRectDistance(box: Box, corner: f32, px: f32, py: f32) f32 {
    const half_w = box.w / 2;
    const half_h = box.h / 2;
    const qx = @abs(px - (box.x + half_w)) - (half_w - corner);
    const qy = @abs(py - (box.y + half_h)) - (half_h - corner);
    const outside = std.math.hypot(@max(qx, 0), @max(qy, 0));
    return outside + @min(@max(qx, qy), 0) - corner;
}

fn segmentDistance(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32) f32 {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const length_squared = dx * dx + dy * dy;
    const along = if (length_squared == 0) 0 else std.math.clamp(((px - x0) * dx + (py - y0) * dy) / length_squared, 0, 1);
    return std.math.hypot(px - (x0 + along * dx), py - (y0 + along * dy));
}

test {
    _ = @import("raster_tests.zig");
}
