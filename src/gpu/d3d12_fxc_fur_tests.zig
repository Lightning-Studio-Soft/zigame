//! The fur's pipelines, built on Direct3D 12 through FXC (`d3d12_fxc_fixture.zig`).
//! They have a file of their own, so that a change to a hair has its answer in
//! minutes. Pipelines are made and nothing is submitted: the card draws nothing.
const std = @import("std");
const fxc = @import("d3d12_fxc_fixture.zig");
const forward = @import("forward_pipeline.zig");
const post_pipeline = @import("post_pipeline.zig");
const velocity_pass = @import("velocity_pass.zig");
const world_renderer = @import("world_renderer.zig");

const allocator = std.testing.allocator;

test "on Direct3D 12 through FXC a coat of fur compiles, with bounced light and without" {
    var rig: fxc.Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const checker = &rig.checker;
    checker.open("what a coat stands on", .{});
    var pipeline = forward.ForwardPipeline.init(rig.gpu.device, rig.gpu.queue, world_renderer.target_format, post_pipeline.hdr_format, 16, 16, .{});
    defer pipeline.deinit();
    var velocity = velocity_pass.VelocityPass.init(allocator, rig.gpu.device, rig.gpu.queue);
    defer velocity.deinit();
    checker.close();
    // Both colour targets write depth. Pair each with one of the two
    // shadow shaders so every entry point is compiled once per mesh type.
    for ([_]bool{ false, true }) |bounces| {
        pipeline.probes = bounces;
        for ([_]bool{ false, true }) |skin| for ([_]bool{ false, true }) |hdr| {
            checker.open("fur colour, depth and shadows, bounced light {}, skinned {}, hdr {}, detailed shadows {}", .{ bounces, skin, hdr, hdr });
            pipeline.fur.ask(&pipeline, skin, hdr, if (hdr) 6 else 2);
            checker.close();
        };
    }
    for ([_]bool{ false, true }) |skin| {
        checker.open("fur motion, skinned {}", .{skin});
        velocity.askFur(&pipeline, skin);
        checker.close();
    }
    // Nothing was put off: each of them is there. A shadow has no bounced light.
    for (pipeline.fur.variants, 0..) |lit, bounces| for (lit) |row| for (row, 0..) |slot, pass| {
        try std.testing.expectEqual(bounces == 0 or pass < 2, slot.pipeline != null);
    };
    try rig.finish("the fur");
}
