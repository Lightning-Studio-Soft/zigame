//! **Which sky is drawn with several scenes loaded**, measured in pixels
//! (D19 x D20): a level
//! loaded under the start scene may bring an `Environment` of its own, and
//! the start scene's is the one the renderer draws — the lowest id, the rule
//! every singleton a level brings follows. A level's sky shows once the base
//! has none. Rendered by the headless renderer `zigame screenshot` and
//! `probe_pixels` use, over the top strip of the frame, which is sky.
//!
//! Run first with `environment.owner` picking the HIGHEST id (the most
//! recently loaded scene's): the sky strip went black the moment level two
//! was added and the test failed on the first comparison.
const std = @import("std");
const headless = @import("headless.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Session = ops_mod.Session;

/// The mean luma of the top tenth of the frame: the sky in the sandbox's view.
fn skyLuma(session: *Session) !f64 {
    const probe = try session.ops().probePixels(.{ .x = 0, .y = 0, .width = 160, .height = 9, .render_width = 160, .render_height = 90 });
    return probe.luma_mean;
}

test "with a level's Environment loaded under the start scene, the start scene's sky is drawn, and the level's once the base has none" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the scene environment render test\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    {
        // The sandbox opens under a noon sky; the night level is nothing but
        // a black one.
        var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Skies", .{ .git = false });
        defer project.deinit();
        try project.writeFile("scenes/night.json",
            \\{"zigame_scene":1,"entities":[
            \\{"id":0,"name":"Night","parent":null,"components":{"Environment":{"sky":"color","sky_color":[0,0,0,1]}}}
            \\]}
        );
    }
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    const noon = try skyLuma(session);
    try expect(noon > 0.1);

    // Level two's sky comes with it, and is not the one drawn.
    try session.ops().loadSceneWith(.{ .path = "scenes/night.json", .mode = .additive });
    try expect(session.scene_set.count == 2);
    const both = try skyLuma(session);
    if (@abs(both - noon) > 0.01) {
        std.debug.print("sky luma: {d:.3} alone, {d:.3} with the night level loaded under it\n", .{ noon, both });
        return error.LevelSkyDrawn;
    }

    // The base's Environment gone: the level's black sky is the one drawn.
    const base_sky = session.findEntityByName("Environment") orelse return error.SandboxHasNoSky;
    try session.ops().destroy(base_sky);
    const night = try skyLuma(session);
    if (noon - night < 0.1) {
        std.debug.print("sky luma: {d:.3} under noon, {d:.3} under the night level's black sky\n", .{ noon, night });
        return error.LevelSkyNotDrawn;
    }
}
