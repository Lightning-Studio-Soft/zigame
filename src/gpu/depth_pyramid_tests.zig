//! The CPU half of the depth pyramid (docs/RENDERING.md → "What hides what"):
//! its levels, and which draws may occlude. What the GPU does with them is
//! `world_occlusion_render_tests.zig` and `crowd/render_tests.zig`.
const std = @import("std");
const zm = @import("zmath");
const depth_pyramid = @import("depth_pyramid.zig");
const forward = @import("forward_pipeline.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "depth pyramid: the pyramid halves the screen, rounding up, down to one texel, its levels end to end" {
    const shape = depth_pyramid.Shape.of(1920, 1080);
    try expectEqual([3]u32{ 0, 960, 540 }, shape.levels[0]);
    try expectEqual([3]u32{ 960 * 540, 480, 270 }, shape.levels[1]);
    // 1920 x 1080: 960, 480, 240, 120, 60, 30, 15, 8, 4, 2, 1 across, and
    // 540, 270, 135, 68, 34, 17, 9, 5, 3, 2, 1 down: eleven levels.
    try expectEqual(@as(u32, 11), shape.count);
    try expectEqual([3]u32{ shape.levels[6][0] + 15 * 9, 8, 5 }, shape.levels[7]);
    try expectEqual(@as(u32, 1), shape.levels[10][1]);
    try expectEqual(@as(u32, 1), shape.levels[10][2]);
    var floats: u64 = 0;
    for (shape.levels[0..shape.count]) |level| {
        try expectEqual(@as(u32, @intCast(floats)), level[0]);
        floats += @as(u64, level[1]) * level[2];
    }
    try expectEqual(floats, shape.floats);
    // Level L's texel covers 2^(L + 1) pixels: the last texel of each level
    // reaches the screen's edge.
    for (shape.levels[0..shape.count], 0..) |level, index| {
        const across = @as(u64, 1) << @intCast(index + 1);
        try expect(level[1] * across >= 1920);
        try expect((level[1] - 1) * across < 1920);
        try expect(level[2] * across >= 1080);
    }

    // A one-pixel screen is one level of one texel; an odd one rounds up.
    const tiny = depth_pyramid.Shape.of(1, 1);
    try expectEqual(@as(u32, 1), tiny.count);
    try expectEqual([3]u32{ 0, 1, 1 }, tiny.levels[0]);
    try expectEqual([3]u32{ 0, 81, 61 }, depth_pyramid.Shape.of(161, 121).levels[0]);

    // A test's parameters carry the matrix, the screen and the levels.
    const params = shape.params(zm.identity());
    try expectEqual([4]u32{ 1920, 1080, 11, 1 }, params.screen);
    try expectEqual([4]u32{ 960 * 540, 480, 270, 0 }, params.levels[1]);
    try expectEqual(@as(f32, 1), params.view_proj[0]);
    try expectEqual(@as(f32, 1), params.view_proj[15]);
    try expectEqual([4]u32{ 0, 0, 0, 0 }, (depth_pyramid.Params{}).screen);
}

test "depth pyramid: only what the main pass draws opaque, with the standard vertex stage and no discard, occludes" {
    const plain = forward.DrawCommand{
        .vertex_buffer = null,
        .vertex_count = 24,
        .index_buffer = null,
        .index_count = 36,
        .instance_buffer = null,
        .instance_offset = 0,
        .instance_count = 1,
        .material_bind_group = null,
        .cast_shadows = true,
        .alpha_cutoff = 0,
        .translucent = false,
        .double_sided = false,
        .skin_vertex_buffer = null,
        .joint_offset = 0,
    };
    try expect(depth_pyramid.isOccluder(&plain));
    var double_sided = plain;
    double_sided.double_sided = true;
    try expect(depth_pyramid.isOccluder(&double_sided));
    var see_through = plain;
    see_through.translucent = true;
    try expect(!depth_pyramid.isOccluder(&see_through));
    var cutout = plain;
    cutout.alpha_cutoff = 0.5;
    try expect(!depth_pyramid.isOccluder(&cutout));
    // It ends where its maps do (`Material.depth_cut`).
    var cut = plain;
    cut.surface = .initMany(&.{ .depth, .cut });
    try expect(!depth_pyramid.isOccluder(&cut));
    var deep = plain;
    deep.surface = .initOne(.depth);
    try expect(depth_pyramid.isOccluder(&deep));
    var shadow_only = plain;
    shadow_only.shadow_only = true;
    try expect(!depth_pyramid.isOccluder(&shadow_only));
    var none = plain;
    none.instance_count = 0;
    try expect(!depth_pyramid.isOccluder(&none));
    const indirect = forward.IndirectDraw{ .main = .{ null, null }, .main_group = null, .args = null, .main_offset = 0 };
    var crowd = plain;
    crowd.indirect = &indirect;
    try expect(!depth_pyramid.isOccluder(&crowd));
}
