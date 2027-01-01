//! The renderer's lit pipelines, every variant of them, built on Direct3D 12
//! through FXC (`d3d12_fxc_fixture.zig`).
const fxc = @import("d3d12_fxc_fixture.zig");
const forward = @import("forward_pipeline.zig");
const world_renderer = @import("world_renderer.zig");

test "on Direct3D 12 through FXC every lit pipeline compiles" {
    var rig: fxc.Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const checker = &rig.checker;
    var renderer: world_renderer.WorldRenderer = undefined;
    rig.start(&renderer);
    defer renderer.deinit();

    // Every lit variant a draw can ask for, the second UV layout and the
    // occlusion map included (`warmUp` leaves those two to the first model
    // that needs one), with light probes and without, and those of a scene with
    // a `Weather`, which no blended draw asks for. One at a time, so each failure
    // names its variant. Three ways to be weathered and two kinds of sun, in the
    // highest bits.
    for (0..2 << 11) |bits| {
        if (bits >> 9 & 3 == 3) continue;
        // (A hard sun's lean ones are the same there, `PipelineBase.suns`.)
        const variant: forward.LitVariant = @bitCast(@as(u13, @intCast(bits)));
        const weathered = variant.weather != .none;
        // Nor do its toon steps, its weather or its maps change what a soft sun reads.
        if (variant.soft_sun and (weathered or variant.uv1 or variant.occlusion_map or variant.double_sided or !variant.toon)) continue;
        if (variant.translucent and (!variant.holes or weathered)) continue;
        // The maps' own switches change nothing the weather's code reads.
        if (weathered and variant.uv1 != variant.occlusion_map) continue;
        // Nor what the probes add; and those two together are tried with what
        // a scene in the weather draws most.
        if (variant.probes and (variant.uv1 or variant.occlusion_map)) continue;
        if (variant.probes and weathered and (!variant.holes or variant.double_sided or !variant.hdr)) continue;
        if (variant.probes and variant.soft_sun and (variant.skinned or !variant.hdr)) continue;
        checker.open("lit pipeline {any}", .{variant});
        renderer.pipeline.ensureLit(variant);
        checker.close();
    }
    checker.open("warmUp", .{});
    renderer.warmUp();
    checker.close();
    checker.open("warmUp with light probes", .{});
    renderer.pipeline.useProbes(true);
    checker.close();
    try rig.finish("the lit pipelines");
}
