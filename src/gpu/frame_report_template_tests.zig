//! **Every template on the real graphics card, just made and asked once**
//! (docs/TESTING.md → "Why is it slow?"): "Fast enough", whatever its first
//! pictures took. The clock beside it stands still, so the answer is about
//! the graphics card alone; the same on written-down times, for every
//! computer, is `ops/frame_report_template_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const harness = @import("../harness/harness.zig");
const templates = @import("../project/templates.zig");
const Scene = @import("measured_scene_fixture.zig").Scene;

const testing = std.testing;
const allocator = std.testing.allocator;

fn still(_: *anyopaque) i96 {
    return 0;
}

test "every template is fast enough on this graphics card, asked once right after the start" {
    const device = try headless.sharedDevice();
    // A processor that plays the graphics card is not fast enough for a game.
    if (device.software or wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUFeatureName_TimestampQuery) == 0) return error.SkipZigTest;
    for (&(templates.all ++ templates.examples)) |*template| {
        errdefer std.debug.print("of the template {s}\n", .{template.name});
        var scene = try Scene.of(template.name);
        defer scene.deinit();
        const session = scene.session;
        var nothing: u8 = 0;
        session.setPerfClock(.{ .virtual = .{ .ctx = &nothing, .read = still } });
        defer session.setPerfClock(null);
        try session.ops().setPlayState(.playing);
        try session.ops().step(90);
        const answer = try session.ops().perfReport(allocator, .{});
        defer answer.deinit();
        std.debug.print("[templates] {s}: {s}\n", .{ template.name, answer.report.verdict });
        try testing.expect(std.mem.startsWith(u8, answer.report.verdict, "Fast enough: "));
        try testing.expect(!answer.report.over and answer.report.gpu_ms != null);
    }
}
