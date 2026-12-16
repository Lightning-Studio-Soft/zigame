//! `SessionRenderer.renderFrame` — what `zigame bench --render WxH` draws
//! every measured frame with (docs/TESTING.md → "Targets"): the session's
//! world from its game camera into an offscreen target it keeps between
//! frames, waited for, never read back.
const std = @import("std");
const headless = @import("headless.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;

test "bench's offscreen frame draws the session's world, keeps one target, and gives it back" {
    const device = try headless.sharedDevice();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    const baseline = headless.census(device.instance);
    {
        var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
        defer renderer.deinit();
        const backend = renderer.renderer();

        const first = try backend.renderFrame(session, 320, 180);
        // The sandbox's ground, cube and friends were drawn.
        try std.testing.expect(first.draw_calls > 0);
        try std.testing.expect(first.triangles > 0);
        const warmed = headless.census(device.instance);

        // The same size again: the kept target, no new texture per frame.
        for (0..4) |_| _ = try backend.renderFrame(session, 320, 180);
        const steady = headless.census(device.instance);
        try std.testing.expectEqual(warmed.textures, steady.textures);
        try std.testing.expectEqual(warmed.texture_views, steady.texture_views);

        // A new size replaces the target rather than adding one.
        _ = try backend.renderFrame(session, 200, 100);
        try std.testing.expectEqual(warmed.textures, headless.census(device.instance).textures);
    }
    // And the renderer gives all of it back.
    const after = headless.census(device.instance);
    try std.testing.expectEqual(baseline.textures, after.textures);
    try std.testing.expectEqual(baseline.texture_views, after.texture_views);
}
