//! Tests for `render_scale.zig`: the two sizes of a frame.
const std = @import("std");
const render_scale = @import("render_scale.zig");

const FrameSize = render_scale.FrameSize;
const expectEqual = std.testing.expectEqual;

test "render_scale: without a resolution, and at 1, a frame is drawn as large as it is shown" {
    try expectEqual(FrameSize.native(1920, 1080), FrameSize.of(null, 1920, 1080));
    const one = FrameSize.of(.{ .scale = 1 }, 1920, 1080);
    try expectEqual(FrameSize.native(1920, 1080), one);
    try std.testing.expect(!one.resized());
    try expectEqual(@as(f32, 0), one.textureBias());
}

test "render_scale: a flat game drawn with every pixel is not rebuilt, unless its size may change" {
    const every = FrameSize.of(.{}, 640, 360);
    const half = FrameSize.of(.{ .scale = 0.5 }, 640, 360);
    try expectEqual(false, every.rebuilt(null, false));
    try expectEqual(true, every.rebuilt(.{}, false));
    try expectEqual(false, every.rebuilt(.{}, true));
    try expectEqual(true, every.rebuilt(.{ .frame_rate = 60 }, true));
    try expectEqual(true, half.rebuilt(.{ .scale = 0.5 }, true));
    try expectEqual(false, half.rebuilt(.{ .scale = 0.5, .upscaler = .spatial }, true));
}

test "render_scale: a share of the side, the screen's own shape, and textures as sharp as the screen's" {
    const half = FrameSize.of(.{ .scale = 0.5 }, 3840, 2160);
    try expectEqual([2]u32{ 1920, 1080 }, [2]u32{ half.width, half.height });
    try expectEqual([2]u32{ 3840, 2160 }, [2]u32{ half.shown_width, half.shown_height });
    try expectEqual(@as(f32, -1), half.textureBias());
    try expectEqual(@as(u32, 2160), half.detailHeight());
    // 1286.4 by 723.6 rounds to another shape: the camera keeps the screen's.
    const third = FrameSize.of(.{ .scale = 0.67 }, 1920, 1080);
    try expectEqual([2]u32{ 1286, 724 }, [2]u32{ third.width, third.height });
    try expectEqual(@as(f32, 1920.0 / 1080.0), third.aspect());
}

test "render_scale: more pixels than the screen's read the textures their own size asks for" {
    const double = FrameSize.of(.{ .scale = 2 }, 1280, 720);
    try expectEqual([2]u32{ 2560, 1440 }, [2]u32{ double.width, double.height });
    try expectEqual(@as(f32, 0), double.textureBias());
    try expectEqual(@as(u32, 1440), double.detailHeight());
    // No side longer than a texture may be, and still the screen's shape.
    const wide = FrameSize.of(.{ .scale = 2 }, 7680, 4320);
    try expectEqual([2]u32{ 8192, 4608 }, [2]u32{ wide.width, wide.height });
    // A target of one pixel, or one past the longest side, is still drawn.
    try expectEqual([2]u32{ 1, 1 }, [2]u32{ FrameSize.of(.{ .scale = 0.33 }, 1, 1).width, FrameSize.of(.{ .scale = 0.33 }, 1, 1).height });
    try std.testing.expect(!FrameSize.of(.{ .scale = 2 }, 9000, 500).resized());
}
