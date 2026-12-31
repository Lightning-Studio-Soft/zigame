//! Water one sees into, built on Direct3D 12 through FXC (`d3d12_fxc_fixture.zig`).
//! It has a file of its own, so that a change to the water has its answer in minutes.
const std = @import("std");
const fxc = @import("d3d12_fxc_fixture.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const water_chops = @import("water_chops.zig");
const water_pipeline = @import("water_pipeline.zig");
const world_renderer = @import("world_renderer.zig");

test "on Direct3D 12 through FXC water_detail compiles at every picture quality, from over it and from in it" {
    var rig: fxc.Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const checker = &rig.checker;
    var renderer: world_renderer.WorldRenderer = undefined;
    rig.start(&renderer);
    defer renderer.deinit();
    const pipeline = &renderer.pipeline;

    checker.open("the picture of the small waves", .{});
    var chops = water_chops.Chops.create(rig.gpu.device);
    defer chops.deinit();
    checker.close();

    // Windows' software driver is given one of them alone, and all have to compile there as well.
    try std.testing.expect(!pipeline.misreads_rays);
    // The lower qualities have a hard sun, and are drawn into a picture of light.
    for (std.enums.values(rendering_settings.WaterDetail)) |detail| for ([_]bool{ true, false }) |hdr| {
        if (detail != .full and !hdr) continue;
        pipeline.water.detail = detail;
        pipeline.soft_sun = hdr and detail == .full;
        for (std.enums.values(water_pipeline.Side)) |side| {
            checker.open("water, {t}, {t}, hdr {}, under a soft sun {}", .{ side, detail, hdr, pipeline.soft_sun });
            const made = pipeline.water.own(pipeline, side, hdr);
            checker.close();
            try std.testing.expect(made != null);
        }
    };
    try rig.finish("the water");
}
