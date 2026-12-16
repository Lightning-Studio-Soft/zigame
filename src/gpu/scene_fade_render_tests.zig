//! **A `SceneLoader`'s transition, measured in pixels** (docs/PROJECT_FORMAT.md → "Several scenes at once"): the picture fades out
//! to the loader's colour frame by frame, is fully covered on the frame the
//! change is made, and comes back frame by frame — through the one screen
//! overlay route every host draws with (`gpu/screen_overlay.zig`), on the
//! headless renderer `zigame screenshot` and `probe_pixels` use.
//!
//! Run first with the fade node left out of `screen_overlay.draw`: the luma at
//! the swap was the unfaded picture's and the test failed on
//! `covered < 0.02`.
const std = @import("std");
const headless = @import("headless.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Session = ops_mod.Session;

/// The whole frame's mean luma, through the op the agent asks.
fn luma(session: *Session) !f64 {
    const probe = try session.ops().probePixels(.{ .render_width = 160, .render_height = 90 });
    return probe.luma_mean;
}

fn doorProject(root: []const u8) !void {
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Fade", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scenes/level2.json", "{\"zigame_scene\":1,\"entities\":[]}\n");
}

test "a SceneLoader fades out to its colour frame by frame, covers the swap, and fades back in" {
    const device = headless.sharedDevice() catch |err| {
        std.debug.print("no GPU ({s}); skipping the fade render test\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    for ([_]struct { color: []const u8, covered_luma: f64 }{
        .{ .color = "[0,0,0,1]", .covered_luma = 0 },
        .{ .color = "[1,1,1,1]", .covered_luma = 1 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        defer allocator.free(root);
        try doorProject(root);
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
        defer renderer.deinit();
        session.setRenderer(renderer.renderer());

        // A door with no volume that opens level two additively the moment
        // it is played, over half a second each way.
        const components = try std.fmt.allocPrint(allocator, "{{\"SceneLoader\":{{\"scene\":\"scenes/level2.json\",\"mode\":\"additive\",\"on_enter\":false,\"load_now\":true,\"fade\":0.5,\"fade_in\":0.5,\"fade_color\":{s}}}}}", .{case.color});
        defer allocator.free(components);
        _ = try session.ops().spawn(.{ .name = "Door", .components_json = components });
        const clear = try luma(session);

        try session.ops().setPlayState(.playing);
        // Frame 1 sets it off; the fade starts at nothing.
        try session.ops().step(1);
        try std.testing.expectApproxEqAbs(clear, try luma(session), 0.03);
        // Half way (15 of 30 frames): between the picture and the colour.
        try session.ops().step(15);
        const half = try luma(session);
        try expect(@abs(half - clear) > 0.05);
        try expect(@abs(half - case.covered_luma) > 0.05);
        // The frame that reaches the end makes the change: fully covered.
        var frames: usize = 0;
        while (session.scene_set.count < 2) : (frames += 1) {
            if (frames > 20) return error.SwapNeverHappened;
            try session.ops().step(1);
        }
        const covered = try luma(session);
        if (@abs(covered - case.covered_luma) >= 0.02) {
            std.debug.print("fade {s}: covered luma {d:.3}, want {d}\n", .{ case.color, covered, case.covered_luma });
            return error.NotCovered;
        }
        // And back: half way in, then the picture again.
        try session.ops().step(15);
        const coming_back = try luma(session);
        try expect(@abs(coming_back - covered) > 0.05);
        try session.ops().step(15);
        try std.testing.expectApproxEqAbs(clear, try luma(session), 0.05);
        try expect(session.sceneFade().alpha == 0);
    }
}
