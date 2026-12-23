//! How large a frame's scene is drawn, against how large it is shown
//! (docs/RENDERING.md → "Render scale"). Numbers only, no GPU: the renderer
//! draws the scene and its effects at `width` by `height`, and `upscaler.zig`
//! makes the picture `shown_width` by `shown_height` of it.
const std = @import("std");
const builtin = @import("builtin");
const rendering_settings = @import("../project/rendering_settings.zig");

/// The longest side of a picture the device was asked for
/// (`maxTextureDimension2D`, WebGPU's default): a larger one is drawn at this.
pub const longest_side = 8192;

/// One frame's two sizes, in pixels.
pub const FrameSize = struct {
    /// What the scene and its effects are drawn at.
    width: u32,
    height: u32,
    /// What the screen shows: the target's own size, which the HUD, the
    /// editor's lines and the composite are drawn at.
    shown_width: u32,
    shown_height: u32,

    /// Drawn as large as it is shown.
    pub fn native(width: u32, height: u32) FrameSize {
        return .{ .width = width, .height = height, .shown_width = width, .shown_height = height };
    }

    /// The size `resolution` asks for on a target of `width` by `height`;
    /// `native` without one.
    pub fn of(resolution: ?rendering_settings.Resolution, width: u32, height: u32) FrameSize {
        const asked = (resolution orelse return native(width, height)).scale;
        if (!(asked > 0) or asked == 1) return native(width, height);
        const longest: f32 = @floatFromInt(@max(width, height, 1));
        const scale = @min(asked, @max(@as(f32, longest_side) / longest, 1));
        return .{ .width = scaled(width, scale), .height = scaled(height, scale), .shown_width = width, .shown_height = height };
    }

    fn scaled(side: u32, scale: f32) u32 {
        return @max(1, @as(u32, @round(@as(f32, @floatFromInt(side)) * scale)));
    }

    /// Whether the picture has to be made another size before it is shown.
    pub fn resized(self: FrameSize) bool {
        return self.width != self.shown_width or self.height != self.shown_height;
    }

    /// The drawn pixels in one shown pixel, along each side.
    pub fn ratio(self: FrameSize) [2]f32 {
        return .{
            @as(f32, @floatFromInt(self.width)) / @as(f32, @floatFromInt(@max(self.shown_width, 1))),
            @as(f32, @floatFromInt(self.height)) / @as(f32, @floatFromInt(@max(self.shown_height, 1))),
        };
    }

    /// The shape of the screen, whatever the drawn size was rounded to.
    pub fn aspect(self: FrameSize) f32 {
        return @as(f32, @floatFromInt(self.shown_width)) / @as(f32, @floatFromInt(self.shown_height));
    }

    /// How many levels sharper a texture is read, so a smaller picture asks
    /// for the texels the shown one would have. Never blurrier: a larger
    /// picture reads what its own pixels need, and averages it.
    pub fn textureBias(self: FrameSize) f32 {
        if (!self.resized()) return 0;
        return @min(0, @log2(self.ratio()[1]));
    }

    /// The height a choice of detail is made for: what the viewer sees, or
    /// more when more is drawn.
    pub fn detailHeight(self: FrameSize) u32 {
        return @max(self.height, self.shown_height);
    }

    /// Whether `resolution` has this frame's picture rebuilt from the frames
    /// before it (`temporal_upscaler.zig`). A larger picture has samples to
    /// spare, and a browser's frame has no time for it: both stay with the
    /// frame they have. So does a `flat` game drawn with every pixel: each is its
    /// artist's own already, and an average over time only softens it. While a rate
    /// is held the next frame may be smaller, and the look has to stay the same.
    pub fn rebuilt(self: FrameSize, resolution: ?rendering_settings.Resolution, flat: bool) bool {
        if (builtin.target.cpu.arch.isWasm()) return false;
        const asked = resolution orelse return false;
        if (flat and !self.resized() and asked.frame_rate <= 0) return false;
        return asked.upscaler == .temporal and self.width <= self.shown_width and self.height <= self.shown_height;
    }
};

test {
    _ = @import("render_scale_tests.zig");
}
