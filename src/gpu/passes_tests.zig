//! The pass timers on a real device (docs/TESTING.md → "GPU time, pass by
//! pass"): a benched frame names its passes, counts the pixels they shaded,
//! and costs nothing to a renderer nobody times.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const passes = @import("passes.zig");
const world_renderer = @import("world_renderer.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");

const allocator = std.testing.allocator;

fn canTime(device: *const headless.HeadlessDevice) bool {
    return wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUFeatureName_TimestampQuery) != 0;
}

fn find(gpu: api.GpuTimes, name: []const u8) ?api.GpuPassTime {
    for (gpu.passes) |pass| if (std.mem.eql(u8, pass.name, name)) return pass;
    return null;
}

test "gpu passes: a rendered bench names each pass, its time and its pixels" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;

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
    var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    const result = try session.ops().bench(allocator, .{ .frames = 6, .render_width = 320, .render_height = 180 });
    defer ops_mod.Session.freeBenchResult(allocator, result);

    const gpu = result.gpu orelse return error.NoPassTimes;
    try std.testing.expectEqual(@as(u64, 6), gpu.frames);
    const main = find(gpu, "main") orelse return error.NoMainPass;
    try std.testing.expect(main.best_ms.? > 0);
    try std.testing.expect(main.ms_per_frame.? >= main.best_ms.?);
    // The sky covers what no mesh does: every pixel is shaded at least once.
    if (wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUNativeFeature_PipelineStatisticsQuery) != 0) {
        try std.testing.expect(main.pixels >= 320 * 180);
        // At least one vertex for every three corners, at most every corner.
        try std.testing.expect(main.vertices > 0 and main.vertices <= result.triangles * 3 + 16);
    }
    const shadow = find(gpu, "sun_shadow") orelse return error.NoShadowPass;
    try std.testing.expect(result.mesh_bytes > 0);
    try std.testing.expect(shadow.passes >= 1);
    // The passes are inside the frame's span, and the costliest comes first. By
    // their means: a shadow map that is kept is drawn in some of the frames, and
    // its cheapest one may cost more than a whole frame without it.
    var sum: f64 = 0;
    for (gpu.passes, 0..) |pass, index| {
        sum += pass.ms_per_frame.?;
        if (index > 0) try std.testing.expect(gpu.passes[index - 1].ms_per_frame.? >= pass.ms_per_frame.?);
    }
    // Also on an Apple GPU, which works on one pass's vertices while it shades
    // another's pixels: what two passes share counts for one of them.
    try std.testing.expect(sum <= gpu.ms_per_frame.? * 1.01);

    // A host's own frame reaches `get_perf` by the door its counts do.
    {
        const before = try session.ops().getPerf(allocator);
        defer ops_mod.Session.freePerfResult(allocator, before);
        try std.testing.expect(before.gpu == null);
    }
    session.noteRender(try session.renderer.?.renderFrame(session, 320, 180));
    const perf = try session.ops().getPerf(allocator);
    defer ops_mod.Session.freePerfResult(allocator, perf);
    try std.testing.expect(find(perf.gpu.?, "main") != null);
}

test "gpu passes: a stamp that is not this pass's is no time" {
    const ticksOf = passes.PassTimers.ticksOf;
    try std.testing.expectEqual(@as(?u64, 741_666), ticksOf(4884307036239500, 4884307036981166));
    // Faster than the clock ticks: measured, and 0.
    try std.testing.expectEqual(@as(?u64, 0), ticksOf(100, 100));
    // The end of the frame before, one never written, and a driver's error.
    try std.testing.expectEqual(@as(?u64, null), ticksOf(4884307043049250, 4884307036981166));
    try std.testing.expectEqual(@as(?u64, null), ticksOf(4884307036239500, 0));
    try std.testing.expectEqual(@as(?u64, null), ticksOf(0, 4884307036239500));
    try std.testing.expectEqual(@as(?u64, null), ticksOf(4884307036239500, std.math.maxInt(u64)));
}

test "gpu passes: a stamp of any size is a number of nanoseconds" {
    const nsOf = passes.PassTimers.nsOf;
    try std.testing.expectEqual(830, nsOf(10, 83));
    try std.testing.expectEqual(4884307036239500, nsOf(4884307036239500, 1));
    try std.testing.expectEqual(std.math.maxInt(u64), nsOf(std.math.maxInt(u64) - 1, 83.333));
}

test "gpu passes: a frame whose queries are resolved once it is done is timed the same, frame after frame" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    const Transform = @import("../math/transform.zig").Transform;
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, Transform.ident.withScale(40).translate(.{ 0, 0, -20, 0 }));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(wall, components.MeshRenderer, mesh);

    // The way Metal needs it, on whatever backend this is.
    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    clock.resolve_waits = false;
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    // More frames than may be on their way at once.
    for (0..10) |_| {
        clock.beginFrame();
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
        allocator.free(pixels);
        clock.endFrame();
        clock.finish();
        const frame = clock.latest() orelse return error.NoPassTimes;
        const main = for (frame.slice()) |*pass| {
            if (std.mem.eql(u8, pass.name.slice(), "main")) break pass;
        } else return error.NoMainPass;
        try std.testing.expectEqual(@as(u32, 0), main.untimed);
        try std.testing.expect(main.ns > 0);
        try std.testing.expect(frame.span_ns.? >= main.ns);
        try std.testing.expect(clock.latest() == null);
    }
}

test "gpu passes: the HUD has a time where an encoder writes none between passes, and none when dvui began passes of its own" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const hud_dvui = @import("hud_dvui.zig");
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var target = try world_renderer.ColorTarget.create(device.device, 256, 256);
    defer target.deinit();
    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    // The way Metal needs it, on whatever backend this is.
    clock.scopes = false;
    clock.resolve_waits = false;

    const nodes = [_]@import("../ui/layout.zig").Node{
        .{ .kind = .panel, .rect = .{ .x = 0, .y = 0, .w = 200, .h = 200 }, .color = .{ 1, 0, 0, 1 } },
    };
    clock.beginFrame();
    overlay.drawScreens(&nodes, target.view, 256, 256);
    clock.endFrame();
    clock.finish();
    var frame = clock.latest() orelse return error.NoPassTimes;
    try std.testing.expectEqualStrings("hud", frame.passes[0].name.slice());
    try std.testing.expectEqual(@as(u32, 0), frame.passes[0].untimed);
    try std.testing.expect(frame.passes[0].ns > 0);

    // More passes than the first, which is all that has a time.
    clock.beginFrame();
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{});
    const scope = passes.beginScope(encoder, "hud").?;
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = target.view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
    };
    const first = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &.{ .colorAttachmentCount = 1, .colorAttachments = &attachment, .timestampWrites = &scope.writes.? });
    wgpu.wgpuRenderPassEncoderEnd(first);
    wgpu.wgpuRenderPassEncoderRelease(first);
    scope.end(encoder, false);
    @import("submit.zig").submitEncoder(device.queue, encoder, "hud");
    clock.endFrame();
    clock.finish();
    frame = clock.latest() orelse return error.NoPassTimes;
    try std.testing.expectEqual(@as(u32, 1), frame.passes[0].untimed);
    try std.testing.expectEqual(@as(?u64, null), frame.span_ns);
}

test "gpu passes: a window that wants to know how long the GPU works counts nothing, and hears once of a frame, by its number" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try world.setComponent(crate, components.MeshRenderer, mesh);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const clock = &renderer.frame_clock;
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    var heard = [2]u64{ 0, 0 };
    for ([_]u32{ 7, 0, 9 }) |number| {
        try std.testing.expect(!passes.isTiming());
        clock.beginTimes(allocator, device.device, device.queue);
        if (number > 0) clock.mark(number);
        try std.testing.expect(passes.isTiming());
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null));
        clock.end();
        clock.finish();
        const worked = clock.worked(&heard[0]) orelse return error.NoPassTimes;
        try std.testing.expect(worked.milliseconds > 0);
        try std.testing.expectEqual(number, worked.mark);
        try std.testing.expectEqual(@as(?passes.FrameClock.Worked, null), clock.worked(&heard[0]));
        try std.testing.expectEqual(@as(?passes.FrameClock.Worked, worked), clock.worked(&heard[1]));
    }
    // Whoever shows the times still gets the frame.
    const frame = clock.latest() orelse return error.NoPassTimes;
    for (frame.slice()) |pass| try std.testing.expectEqual(@as(u64, 0), pass.fragments);
}

test "gpu passes: what the processor does between two submits is no time of the graphics card's" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const hud_dvui = @import("hud_dvui.zig");
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var target = try world_renderer.ColorTarget.create(device.device, 64, 64);
    defer target.deinit();
    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    const nodes = [_]@import("../ui/layout.zig").Node{
        .{ .kind = .panel, .rect = .{ .x = 0, .y = 0, .w = 60, .h = 60 }, .color = .{ 1, 0, 0, 1 } },
    };
    // A menu is laid out after the scene was handed over: here for a while.
    const wait_ms = 400;
    clock.beginFrame();
    overlay.drawScreens(&nodes, target.view, 64, 64);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(wait_ms), .awake);
    overlay.drawScreens(&nodes, target.view, 64, 64);
    clock.endFrame();
    clock.finish();
    const frame = clock.latest() orelse return error.NoPassTimes;
    try std.testing.expectEqual(@as(u32, 2), frame.passes[0].count);
    // Two small pictures: they never overlap, so they add up to the whole.
    try std.testing.expect(frame.span_ns.? < wait_ms * std.time.ns_per_ms / 2);
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(frame.passes[0].ns)), @as(f64, @floatFromInt(frame.span_ns.?)), 1000);
}

test "gpu passes: a renderer nobody times makes no query set" {
    const device = try headless.sharedDevice();
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2, 6, 1 }, .{ 0, 0, 0, 1 });
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
    defer allocator.free(pixels);
    try std.testing.expect(renderer.frame_clock.timers == null);
}

test "gpu passes: the sky is shaded only where no mesh hides it, and glass still shows it" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    if (wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUNativeFeature_PipelineStatisticsQuery) == 0) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    const Transform = @import("../math/transform.zig").Transform;

    // A wall over the left half of the picture (far past its edges), and the
    // same with a pane of glass over the right half.
    const size = 128;
    var shaded: [2]u64 = undefined;
    var pictures: [2][]u8 = undefined;
    for (0..2) |glass| {
        var world = @import("../ecs/world.zig").World.init(allocator);
        defer world.deinit();
        const sky = try world.createNamedEntity("Sky");
        try world.setComponent(sky, components.Environment, .{});
        for (0..glass + 1) |index| {
            const wall = try world.createNamedEntity(if (index == 0) "Wall" else "Glass");
            const side: f32 = if (index == 0) -1 else 1;
            try world.setComponent(wall, Transform, Transform.ident.withScale(40).translate(.{ 20 * side, 0, -20, 0 }));
            var mesh = components.MeshRenderer{ .cast_shadows = false };
            mesh.setMesh("cube");
            mesh.setMaterial("white");
            try world.setComponent(wall, components.MeshRenderer, mesh);
            if (index == 1) try world.setComponent(wall, components.MaterialComponent, .{ .alpha_mode = .blend, .base_color = .{ 1, 0, 0, 1 }, .alpha = 0.5, .unlit = true });
        }
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
        renderer.frame_clock.begin(allocator, device.device, device.queue);
        pictures[glass] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), size, size, 0, null);
        renderer.frame_clock.end();
        renderer.frame_clock.finish();
        const frame = renderer.frame_clock.latest() orelse return error.NoPassTimes;
        shaded[glass] = for (frame.slice()) |*pass| {
            if (std.mem.eql(u8, pass.name.slice(), "main")) break pass.fragments;
        } else return error.NoMainPass;
    }
    defer for (pictures) |pixels| allocator.free(pixels);

    const screen: u64 = size * size;
    const right = (size / 2 * size + size * 3 / 4) * 4;
    const behind = pictures[0][right..][0..3];
    const through = pictures[1][right..][0..3];
    std.debug.print("\n[sky] {d} of {d} pixels shaded; sky {any}, through red glass {any}\n", .{ shaded[0], screen, behind.*, through.* });
    // Wall and sky are half the picture each. A sky drawn first is one screen
    // and the wall another half.
    try std.testing.expect(shaded[0] >= screen);
    try std.testing.expect(shaded[0] < screen + screen / 8);
    // Red glass over the sky: red it did not have, and half its blue left. A
    // sky drawn after the glass would wipe it out.
    try std.testing.expect(through[0] > behind[0] +| 20);
    try std.testing.expect(through[2] < behind[2] -| 20);
    try std.testing.expect(through[2] > 40);
}

test "gpu passes: every post-processing effect has a time of its own" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    const Transform = @import("../math/transform.zig").Transform;

    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Environment, .{});
    // Shining toward the camera from over the floor: god rays need it in view.
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(.{ 0, 1, 0, 0 }, std.math.pi));
    try world.setComponent(sun, components.LightComponent, .{});
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident.withScale(20).translate(.{ 0, -10, 0, 0 }));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    mesh.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, mesh);
    // A mirror, so the reflections have something to trace.
    try world.setComponent(floor, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.05 });
    const eye = try world.createNamedEntity("Eye");
    try world.setComponent(eye, Transform, Transform.ident.translate(.{ 0, 2, 6, 0 }));
    try world.setComponent(eye, components.CameraComponent, .{});
    try world.setComponent(eye, components.PostProcess, .{
        .bloom = 0.5,
        .fxaa = true,
        .ssao = 1,
        .ssr = 1,
        .depth_of_field = 1,
        .motion_blur = 0.5,
        .taa = true,
        .edges = 1,
        // One pixel wide in a picture this low; at less it is not drawn.
        .painterly = 8,
        .god_rays = 1,
    });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2, 6, 1 }, .{ 0, 0, 0, 1 });
    renderer.frame_clock.begin(allocator, device.device, device.queue);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 128, 96, 0, null);
    defer allocator.free(pixels);
    renderer.frame_clock.end();
    renderer.frame_clock.finish();
    const frame = renderer.frame_clock.latest() orelse return error.NoPassTimes;
    for ([_][]const u8{ "reflection_surface", "reflections", "ssao", "ssao_apply", "taa", "motion_search", "motion_blur", "depth_of_field", "depth_of_field_apply", "painterly", "edges", "god_rays", "postprocess_composite", "postprocess_fxaa" }) |name| {
        for (frame.slice()) |*pass| {
            if (std.mem.eql(u8, pass.name.slice(), name)) break;
        } else {
            std.debug.print("\n[post passes] no time for '{s}'; the frame has:", .{name});
            for (frame.slice()) |*pass| std.debug.print(" {s}", .{pass.name.slice()});
            std.debug.print("\n", .{});
            return error.PassNotTimed;
        }
    }
}

test "gpu passes: a frame with everything in it has a row for each, and what makes a smaller scene the window's size says so" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const Scene = @import("measured_scene_fixture.zig").Scene;
    const words = @import("../harness/frame_report_words.zig");
    var scene: Scene = try .everything();
    defer scene.deinit();
    // Every pass there is: what a picture costs is shown over it too.
    scene.renderer.world.views.shown = .hidden;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const Case = struct {
        /// The project's settings from here on. Null: as they were.
        rendering: ?[]const u8 = null,
        /// Passes it has for its size, and passes it has not.
        has: []const []const u8,
        has_not: []const []const u8,
    };
    const rebuilds = [_][]const u8{ "temporal_follow", "temporal_gather", "temporal_sharpen" };
    const marks = [_][]const u8{ "crowd_motion", "layer_surfaces", "layer_change" };
    for ([_]Case{
        .{ .has = &.{ "velocity", "taa" }, .has_not = &(rebuilds ++ marks ++ [_][]const u8{"upscale"}) },
        .{ .rendering = "{\"resolution\":{\"scale\":0.5}}", .has = &(rebuilds ++ marks ++ [_][]const u8{"velocity"}), .has_not = &.{ "taa", "upscale" } },
        .{ .rendering = "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"spatial\"}}", .has = &(marks ++ [_][]const u8{ "velocity", "taa", "upscale" }), .has_not = &rebuilds },
    }) |case| {
        errdefer std.debug.print("\nwith {s}\n", .{case.rendering orelse "no block"});
        if (case.rendering) |settings| try scene.session.ops().setRenderingSettings(settings);
        // From the third on it has everything to go on from.
        for (0..2) |_| {
            try scene.session.ops().step(1);
            _ = try scene.session.renderer.?.renderFrame(scene.session, 320, 180);
        }
        try scene.session.ops().step(1);
        const stats = try scene.session.renderer.?.renderFrame(scene.session, 320, 180);
        const frame = stats.gpu orelse return error.NoPassTimes;
        errdefer for (frame.slice()) |*pass| std.debug.print(" {s}", .{pass.name.slice()});
        // Past so many the last ones aren't timed at all, whatever rows there are.
        var timed: u32 = 0;
        for (frame.slice()) |*pass| timed += pass.count;
        errdefer std.debug.print("\n{d} passes in {d} rows:", .{ timed, frame.len });
        try std.testing.expect(timed + 128 <= passes.max_slots);
        for (case.has) |name| {
            errdefer std.debug.print("\nno row for '{s}' in:", .{name});
            const pass = for (frame.slice()) |*pass| {
                if (std.mem.eql(u8, pass.name.slice(), name)) break pass;
            } else return error.PassNotTimed;
            try std.testing.expectEqual(0, pass.untimed);
            if (std.mem.eql(u8, name, "taa")) continue;
            const said = try words.passName(arena_state.allocator(), name);
            errdefer std.debug.print("\nit is called \"{s}\"", .{said});
            try std.testing.expect(std.mem.find(u8, said, "`resolution`") != null);
        }
        // And there are some for those that aren't in every picture: a sky that is worked out again, a reflection.
        try std.testing.expect(frame.len + 8 <= gpu_timings.max_passes);
        for (frame.slice()) |*pass| {
            errdefer std.debug.print("\na row for '{s}' among:", .{pass.name.slice()});
            // Where the passes end up that a frame has no row left for.
            try std.testing.expect(!std.mem.eql(u8, pass.name.slice(), "other"));
            for (case.has_not) |name| try std.testing.expect(!std.mem.eql(u8, pass.name.slice(), name));
        }
    }
}

test "gpu passes: what looks all around a pixel does it for a share of them" {
    // What a post-processing pass costs at 3840x2160 is how many pixels it
    // reads, so those that look all around a pixel do it for a share of them.
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    // Metal has no count of the pixels a pass shaded.
    if (wgpu.wgpuDeviceHasFeature(device.device, wgpu.WGPUNativeFeature_PipelineStatisticsQuery) == 0) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const eye = try world.createNamedEntity("Eye");
    try world.setComponent(eye, components.CameraComponent, .{});
    try world.setComponent(eye, components.PostProcess, .{ .ssao = 1, .depth_of_field = 1, .motion_blur = 1 });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2, 6, 1 }, .{ 0, 0, 0, 1 });
    renderer.frame_clock.begin(allocator, device.device, device.queue);
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 160, 96, 0, null);
    defer allocator.free(pixels);
    renderer.frame_clock.end();
    renderer.frame_clock.finish();
    const frame = renderer.frame_clock.latest() orelse return error.NoPassTimes;
    const whole = 160 * 96;
    var dear: u32 = 0;
    for ([_]struct { name: []const u8, most: u64 }{
        // Its distances, then itself.
        .{ .name = "ssao", .most = 2 * whole / 4 },
        .{ .name = "ssao_apply", .most = whole },
        // The motion of every eighth pixel of every eighth row, then the
        // fastest near each.
        .{ .name = "motion_search", .most = 2 * whole / 64 },
        .{ .name = "motion_blur", .most = whole },
        // The picture made smaller, then blurred.
        .{ .name = "depth_of_field", .most = 2 * whole / 4 },
        .{ .name = "depth_of_field_apply", .most = whole },
    }) |expected| {
        var shaded: u64 = 0;
        for (frame.slice()) |*pass| {
            if (std.mem.eql(u8, pass.name.slice(), expected.name)) shaded += pass.fragments;
        }
        std.debug.print("\n[post passes] {s}: {d} pixels of {d}\n", .{ expected.name, shaded, whole });
        if (shaded == 0 or shaded > expected.most) dear += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), dear);
}

test "gpu passes: each light's shadow is timed under its own entity" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const components = @import("../components/mod.zig");
    const Transform = @import("../math/transform.zig").Transform;
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const wall = try world.createNamedEntity("Wall");
    try world.setComponent(wall, Transform, Transform.ident.withScale(4).translate(.{ 0, 0, -6, 0 }));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try world.setComponent(wall, components.MeshRenderer, mesh);
    // A lamp that casts nothing and one that is out come first, so a light's
    // place in the frame is not its place in the scene.
    const bare = try world.createNamedEntity("Bare lamp");
    try world.setComponent(bare, Transform, Transform.ident);
    try world.setComponent(bare, components.LightComponent, .{ .kind = .point, .cast_shadows = false });
    const out = try world.createNamedEntity("Lamp that is out");
    try world.setComponent(out, Transform, Transform.ident);
    try world.setComponent(out, components.LightComponent, .{ .kind = .point, .intensity = 0 });
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, Transform.ident.translate(.{ 0, 1, 0, 0 }));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .range = 20 });
    const spot = try world.createNamedEntity("Spot");
    try world.setComponent(spot, Transform, Transform.ident.translate(.{ 0, 2, 0, 0 }));
    try world.setComponent(spot, components.LightComponent, .{ .kind = .spot, .range = 20 });
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident);
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .shadow_cascades = 2 });

    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // Two pictures of one film: a picture asked for alone draws every map anew.
    renderer.film = true;
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    clock.beginFrame();
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
    allocator.free(pixels);
    clock.endFrame();
    clock.finish();
    const frame = clock.latest() orelse return error.NoPassTimes;

    const expected = [_]struct { u32, u32 }{ .{ sun, 2 }, .{ lamp, 6 }, .{ spot, 1 } };
    try std.testing.expectEqual(expected.len, frame.owners().len);
    for (expected, frame.owners()) |light, owned| {
        try std.testing.expectEqual(light[0], owned.owner);
        try std.testing.expectEqual(light[1], owned.count);
        // Nothing went without a time of its own.
        try std.testing.expectEqual(@as(u32, 0), owned.untimed);
        // On an Apple GPU a pass can run wholly beside the ones before it, which
        // have the time then: a light may be left with none, but not all three.
        if (!builtin.os.tag.isDarwin()) try std.testing.expect(owned.ns > 0);
    }
    // What the shadows' names add up to is what the lights do.
    var by_name: u64 = 0;
    for (frame.slice()) |*pass| if (std.mem.endsWith(u8, pass.name.slice(), "_shadow")) {
        by_name += pass.ns;
    };
    var by_light: u64 = 0;
    for (frame.owners()) |*owned| by_light += owned.ns;
    try std.testing.expect(by_light > 0);
    try std.testing.expectEqual(by_name, by_light);

    // Nothing moved since: the maps are kept, and no light has a pass.
    clock.beginFrame();
    const again = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
    allocator.free(again);
    clock.endFrame();
    clock.finish();
    const still = clock.latest() orelse return error.NoPassTimes;
    try std.testing.expectEqual(0, still.owners().len);
}

test "gpu passes: one of a few things that moves needs no pass but its shadow's, and of many the GPU's own two" {
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    for ([_]bool{ false, true }) |many| try countPasses(device, many);
}

fn countPasses(device: *headless.HeadlessDevice, many: bool) !void {
    const components = @import("../components/mod.zig");
    const Transform = @import("../math/transform.zig").Transform;
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, Transform.ident);
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    var first = sun;
    var last = sun;
    for (0..if (many) 1100 else 8) |index| {
        last = try world.createEntity();
        if (index == 0) first = last;
        try world.setComponent(last, Transform, Transform.ident.translate(.{ @as(f32, @floatFromInt(index % 8)) - 4, @floatFromInt(index / 8), -6, 0 }));
        try world.setComponent(last, components.MeshRenderer, mesh);
    }

    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.film = true;
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    // Metal gives a pass that does nothing no time, and its frame none either.
    for ([_]bool{ false, true }) |changed| {
        if (changed) for ([_]@TypeOf(sun){ first, last }) |moved| {
            try world.setComponent(moved, Transform, Transform.ident.translate(.{ 3, 1, -6, 0 }));
        };
        clock.beginFrame();
        const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
        allocator.free(pixels);
        clock.endFrame();
        clock.finish();
        const frame = clock.latest() orelse return error.NoPassTimes;
        try std.testing.expect(frame.span_ns != null);
        var brought: u32 = 0;
        var sorted: u32 = 0;
        for (frame.slice()) |*pass| {
            brought += @intFromBool(std.mem.eql(u8, pass.name.slice(), "kept_rows"));
            sorted += @intFromBool(std.mem.eql(u8, pass.name.slice(), "shadow_cull"));
        }
        // Rows that are all written at once need no pass either.
        try std.testing.expectEqual(@intFromBool(many and changed), brought);
        try std.testing.expectEqual(@intFromBool(many), sorted);
    }
}

test "gpu passes: the stamps of a frame are not asked for when a part of it was refused or broke off" {
    // The card would wait for stamps that nobody writes until its driver resets it, and the
    // whole screen with it: what is counted here is that nothing is sent.
    const device = try headless.sharedDevice();
    if (!canTime(device)) return error.SkipZigTest;
    const gpu_errors = @import("gpu_errors.zig");
    defer gpu_errors.resetForTest();
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.NoTimers;
    defer clock.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    var target = try world_renderer.ColorTarget.create(device.device, 64, 64);
    defer target.deinit();

    // A frame's own work, refused.
    clock.beginFrame();
    gpu_errors.refuseForTest(0, 1);
    try renderer.render(&world, camera.camera(), &target, 0);
    const drawn = gpu_errors.submitsForTest();
    clock.endFrame();
    try std.testing.expect(drawn > 0);
    try std.testing.expectEqual(drawn, gpu_errors.submitsForTest());

    // Work that was never handed over, and then some that was: its encoder may lie at the same address.
    clock.beginFrame();
    const words: wgpu.WGPUStringView = .{ .data = "broken", .length = 6 };
    const broken = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = words });
    const pass = passes.beginCompute(broken, &.{ .nextInChain = null, .label = words, .timestampWrites = null });
    wgpu.wgpuComputePassEncoderEnd(pass);
    wgpu.wgpuComputePassEncoderRelease(pass);
    wgpu.wgpuCommandEncoderRelease(broken);
    const sound = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = words });
    try std.testing.expect(sound != broken);
    @import("submit.zig").submitEncoder(device.queue, sound, "sound");
    clock.endFrame();
    try std.testing.expectEqual(drawn + 1, gpu_errors.submitsForTest());

    // The next frame is timed as ever.
    clock.beginFrame();
    try renderer.render(&world, camera.camera(), &target, 0);
    clock.endFrame();
    clock.finish();
    try std.testing.expect(clock.latest() != null);
}
