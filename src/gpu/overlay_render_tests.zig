//! What the gizmo overlay actually puts on the screen, measured on a real
//! device — the rig `post_render_tests.zig` and `material_render_tests.zig`
//! established: render twice with one thing changed and compare pixels
//! projected through the renderer's own view-projection, so the assertions
//! survive a camera tweak instead of silently measuring the wrong pixel
//! (docs/RENDERING.md → "Traps": judging a render by eye is not verification).
//!
//! Three claims:
//!
//! 1. A batch with nothing in it is the frame with no overlay at
//!    all (the shipped `zigame run` / screenshot path).
//! 2. A handle drawn in front of the scene lands where its world position
//!    projects to, in the colour asked for.
//! 3. A handle drawn behind an opaque object is still visible, but faded —
//!    which is what the second depth pass exists for.
//!
//! Plus the frame cost at 1280×720 — measured RELATIVE to the same frame with
//! no overlay, best of several runs, because an absolute wall-clock bound in a
//! unit test is flaky the moment anything else touches the GPU (it was: 0.03 ms
//! measured as 0.21 ms with three builds running). The absolute number lives in
//! the printout; the assertion is a ratio and a delta.
//!
//! ⚠ **Relative and best-of-five was still not enough** (2026-09-05): the delta
//! bound stalled past 0.5 ms under a parallel `test:all` in a second worktree,
//! on code that was well under it before and after. So the wall clock here now
//! carries the house rule (docs/TESTING.md): **it is always measured and printed, and asserted only where a
//! clock is evidence** — not on CI, not with `ZIGAME_NO_PERF_ASSERTS`, not with
//! `ZIGAME_BUSY`, and not on a software adapter. What the bench proves that a
//! loaded machine cannot change is asserted **unconditionally** and first
//! (`overlayFactsOk`): the overlay drew, it did not repaint the frame, and it
//! allocated nothing per frame — the last being one of the three regressions
//! the timing bounds exist to catch, caught by a COUNT instead.
//!
//! A machine nobody flagged can be just as busy (other runs sharing it), and
//! a test fails only for a bug. So the one bound asserted is ten times the most
//! such a machine has added (`delta_budget_ms`), and no ratio is: a load can
//! slow one arm and not the other.
const std = @import("std");
const zm = @import("zmath");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const overlay_pipeline = @import("overlay_pipeline.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const bench = @import("../harness/bench.zig");
const blocking_io = @import("../util/blocking_io.zig");
const reference_picture = @import("reference_picture.zig");

const Vec = math.Vec;
const Batch = overlay_pipeline.Batch;
const allocator = std.testing.allocator;

const width: u32 = 256;
const height: u32 = 256;

/// Looking down -Z from +Z, so world X/Y map straight onto screen X/Y.
fn frontCamera() world_renderer.EntityCamera {
    return world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 4), math.vec3(0, 0, 0));
}

fn pixelOf(camera: *const world_renderer.EntityCamera, point: Vec, view_width: u32, view_height: u32) struct { x: usize, y: usize } {
    const aspect = @as(f32, @floatFromInt(view_width)) / @as(f32, @floatFromInt(view_height));
    const view_proj = zm.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const clip = zm.mul(math.vec4(point[0], point[1], point[2], 1.0), view_proj);
    const ndc_x = clip[0] / clip[3];
    const ndc_y = clip[1] / clip[3];
    const px = (ndc_x * 0.5 + 0.5) * @as(f32, @floatFromInt(view_width));
    const py = (1.0 - (ndc_y * 0.5 + 0.5)) * @as(f32, @floatFromInt(view_height));
    return .{
        .x = @intFromFloat(std.math.clamp(px, 1.0, @as(f32, @floatFromInt(view_width - 2)))),
        .y = @intFromFloat(std.math.clamp(py, 1.0, @as(f32, @floatFromInt(view_height - 2)))),
    };
}

/// Mean RGB of the 3×3 patch around where `point` projects.
fn rgbAt(pixels: []const u8, camera: *const world_renderer.EntityCamera, point: Vec) [3]f32 {
    const center = pixelOf(camera, point, width, height);
    var total = [3]f32{ 0, 0, 0 };
    var samples: f32 = 0;
    var row = center.y - 1;
    while (row <= center.y + 1) : (row += 1) {
        var column = center.x - 1;
        while (column <= center.x + 1) : (column += 1) {
            const index = (row * width + column) * 4;
            for (0..3) |channel| total[channel] += @floatFromInt(pixels[index + channel]);
            samples += 1;
        }
    }
    for (&total) |*channel| channel.* /= samples;
    return total;
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-45)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = false });
}

/// One opaque unit cube at the origin, dark enough that a bright overlay
/// colour over it is unmistakable.
fn addCube(world: *World) !void {
    const entity = try world.createNamedEntity("Crate");
    try world.setComponent(entity, Transform, Transform.ident.withScale(2));
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("black");
    try world.setComponent(entity, components.MeshRenderer, mesh);
}

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

/// Render `world` once with `batch` installed on the renderer (null = the
/// shipped path). The batch is a pointer into the caller's frame, exactly as
/// `editor/preview_pane.zig` uses it.
fn renderWith(
    device: *headless.HeadlessDevice,
    world: *const World,
    camera: world_renderer.EntityCamera,
    batch: ?*const Batch,
    view_width: u32,
    view_height: u32,
) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.overlay_batch = batch;
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), view_width, view_height, 0, null);
}

test "(a) an empty overlay batch renders the same frame" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    try addCube(&world);

    var batch = Batch.init(allocator);
    defer batch.deinit();

    const without = try renderWith(device, &world, frontCamera(), null, width, height);
    defer allocator.free(without);
    const with_empty = try renderWith(device, &world, frontCamera(), &batch, width, height);
    defer allocator.free(with_empty);

    try reference_picture.expectSame(without, with_empty);
}

test "visual quality: diagonal overlay edges have partial coverage without game post processing" {
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    const camera = frontCamera();
    const before = try renderWith(device, &world, camera, null, width, height);
    defer allocator.free(before);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    try batch.addTriangle(math.vec3(-1.23, -0.87, 0), math.vec3(1.17, -0.31, 0), math.vec3(-0.47, 1.19, 0), .{ 1, 0, 0, 1 });
    const after = try renderWith(device, &world, camera, &batch, width, height);
    defer allocator.free(after);
    var partial: usize = 0;
    var solid: usize = 0;
    for (0..width * height) |pixel| {
        const offset = pixel * 4;
        if (after[offset + 1] > 5 and after[offset + 1] + 5 < before[offset + 1]) partial += 1;
        if (after[offset] > 245 and after[offset + 1] < 5) solid += 1;
    }
    try std.testing.expect(solid > 100);
    try std.testing.expect(partial > 30);
}

test "visual quality: gizmo arrows and rings render smoothly at normal and fractional display scale" {
    const gizmo = @import("../editor/gizmo.zig");
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    try addCube(&world);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(4, 3, 6), math.vec3(0, 0, 0));
    for ([_]f32{ 1, 1.75 }) |scale| {
        const shot_width: u32 = @intFromFloat(640 * scale);
        const shot_height: u32 = @intFromFloat(480 * scale);
        const view: gizmo.View = .{ .view = camera.viewMatrix(), .proj = camera.projectionMatrix(4.0 / 3.0), .width = @floatFromInt(shot_width), .height = @floatFromInt(shot_height), .scale = scale };
        const frame = gizmo.Frame.world(math.vec3(0, 0, 0), view);
        for ([_]gizmo.Mode{ .translate, .rotate }) |mode| {
            var batch = Batch.init(allocator);
            defer batch.deinit();
            try gizmo.build(&batch, mode, frame, view, null, null);
            try std.testing.expect(!batch.isEmpty());
            const pixels = try renderWith(device, &world, camera, &batch, shot_width, shot_height);
            defer allocator.free(pixels);
            const png = try @import("../image/png.zig").encodeRgba(allocator, shot_width, shot_height, pixels);
            defer allocator.free(png);
            var path_buffer: [128]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/gizmo-{s}@{d:.2}.png", .{ @tagName(mode), scale });
            try std.Io.Dir.cwd().createDirPath(blocking_io.io(), ".zig-cache/ui-review");
            try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = png });
        }
    }
}

test "arrow outline: the tip has dark pixels and the neck stays joined at both display scales" {
    const gizmo = @import("../editor/gizmo.zig");
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    var camera = frontCamera();
    camera.mode = .orthographic;
    camera.ortho_size = 3;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const shot_width: u32 = @intFromFloat(640 * scale);
        const shot_height: u32 = @intFromFloat(480 * scale);
        const view: gizmo.View = .{ .view = camera.viewMatrix(), .proj = camera.projectionMatrix(4.0 / 3.0), .width = @floatFromInt(shot_width), .height = @floatFromInt(shot_height), .scale = scale };
        const frame = gizmo.Frame.world(math.vec3(0, 0, 0), view);
        var batch = Batch.init(allocator);
        defer batch.deinit();
        try gizmo.build(&batch, .translate, frame, view, null, null);
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.overlay_batch = &batch;
        renderer.pipeline.config.clear_color = .{ 0.65, 0.65, 0.65, 1 };
        const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, camera.camera(), shot_width, shot_height, 0, null, .{ .post_process = .{ .enabled = false } });
        defer allocator.free(pixels);
        const png = try @import("../image/png.zig").encodeRgba(allocator, shot_width, shot_height, pixels);
        defer allocator.free(png);
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/arrow-outline@{d:.2}.png", .{scale});
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), ".zig-cache/ui-review");
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = png });
        const tip_column: usize = @intFromFloat(view.width * 0.5 + (gizmo.handle_length_px - 2) * scale);
        const center_row = shot_height / 2;
        // The last two logical pixels belong to the dark outline, including
        // MSAA coverage against the gray background. The old fill reached here.
        for ([_]usize{ center_row - 1, center_row }) |row| {
            const offset = (row * shot_width + tip_column) * 4;
            try std.testing.expect(pixels[offset] < 100);
            try std.testing.expect(pixels[offset + 1] < 100);
            try std.testing.expect(pixels[offset + 2] < 100);
        }
        // Insetting the head must not introduce a dark seam across the shaft.
        const neck_column: usize = @intFromFloat(view.width * 0.5 + (gizmo.handle_length_px - gizmo.arrow_head_px - 2) * scale);
        const fill_column: usize = @intFromFloat(view.width * 0.5 + (gizmo.handle_length_px - 7) * scale);
        for (neck_column..fill_column) |column| {
            const offset = (center_row * shot_width + column) * 4;
            try std.testing.expect(pixels[offset] > 220);
            try std.testing.expect(pixels[offset + 1] < 90);
        }
    }
}

test "(b) a handle in front of the scene lands on its own pixel, in its own colour" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    try addCube(&world);

    const camera = frontCamera();
    const before = try renderWith(device, &world, camera, null, width, height);
    defer allocator.free(before);

    // A red ribbon along +X, well in front of the cube (z = 1.5 with a cube of
    // half-extent 1) so it passes the `Less` depth test.
    const probe = math.vec3(0.5, 0, 1.5);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    try batch.addRibbon(math.vec3(-1.0, 0, 1.5), math.vec3(1.0, 0, 1.5), 0.25, camera.position(), .{ 1, 0, 0, 1 });

    const after = try renderWith(device, &world, camera, &batch, width, height);
    defer allocator.free(after);

    const clean = rgbAt(before, &camera, probe);
    const drawn = rgbAt(after, &camera, probe);
    // Fully opaque red, written straight into a display-referred target: the
    // red channel saturates and the other two go to nothing.
    try std.testing.expect(drawn[0] > 240);
    try std.testing.expect(drawn[1] < 12);
    try std.testing.expect(drawn[2] < 12);
    try std.testing.expect(drawn[0] > clean[0] + 40);

    // And the rest of the picture is untouched: a corner pixel far from the
    // ribbon is the same in both frames.
    const corner = (4 * width + 4) * 4;
    for (before[corner..][0..4], after[corner..][0..4]) |was, is| try std.testing.expect(@abs(@as(i16, was) - is) <= 2);
}

test "(c) the part behind geometry still draws, faded" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    try addCube(&world);

    const camera = frontCamera();
    const before = try renderWith(device, &world, camera, null, width, height);
    defer allocator.free(before);

    // The same red ribbon, now BEHIND the cube (z = -1.5): every pixel of it
    // fails the `Less` test and is drawn by the `Greater` pass instead.
    const probe = math.vec3(0.5, 0, -1.5);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    try batch.addRibbon(math.vec3(-1.0, 0, -1.5), math.vec3(1.0, 0, -1.5), 0.25, camera.position(), .{ 1, 0, 0, 1 });

    const after = try renderWith(device, &world, camera, &batch, width, height);
    defer allocator.free(after);

    const clean = rgbAt(before, &camera, probe);
    const drawn = rgbAt(after, &camera, probe);
    // Visible…
    try std.testing.expect(drawn[0] > clean[0] + 20);
    // …but nowhere near the full-strength pass, which saturated the channel.
    try std.testing.expect(drawn[0] < 160);
}

test "renders at another size in between never leave the overlay sampling a destroyed depth" {
    // What an editor screenshot does between two preview frames: the forward
    // pipeline resizes (its depth texture is released and remade) and back,
    // and a remade depth view can land at the address the overlay's cached
    // bind group was keyed on. Before `ForwardPipeline.depth_generation`
    // that bind group sampled the destroyed texture and wgpu aborted the
    // process ("Texture with 'depth' label has been destroyed", found by
    // `editor/debug_draw_tests.zig` 2026-09-24).
    const device = try gpuOrSkip();
    var world = World.init(allocator);
    defer world.deinit();
    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, .{});
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    try world.setComponent(cube, components.MeshRenderer, mesh);
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var batch = Batch.init(allocator);
    defer batch.deinit();
    try batch.addLine(math.vec3(-1, 0, 1), math.vec3(1, 0, 1), .{ 1, 0, 0, 1 });
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    const generation_before = renderer.pipeline.depth_generation;
    for (0..24) |_| {
        renderer.overlay_batch = &batch;
        const live = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 200, 150, 0, null);
        allocator.free(live);
        renderer.overlay_batch = null;
        const shot = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 97, 61, 0, null);
        allocator.free(shot);
    }
    // Every size change was a new depth texture, and the overlay followed.
    try std.testing.expect(renderer.pipeline.depth_generation >= generation_before + 48);
    try std.testing.expect(renderer.overlay.surface.depth_binds >= 24);
}

test "(d) the overlay pass is cheap next to the frame it draws over" {
    const device = try gpuOrSkip();

    var world = World.init(allocator);
    defer world.deinit();
    try addSun(&world);
    try addCube(&world);

    const camera = frontCamera();
    // Roughly ten times the vertex count of a translate gizmo with its arrow
    // heads and three plane squares.
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var index: usize = 0;
    while (index < 400) : (index += 1) {
        const offset: f32 = @floatFromInt(index);
        const base = math.vec3(-1.0 + offset * 0.005, -1.0 + offset * 0.004, 1.5);
        try batch.addRibbon(base, base + math.vec3(0.4, 0, 0), 0.02, camera.position(), .{ 1, 0.6, 0.1, 1 });
        try batch.addLine(base, base + math.vec3(0, 0.4, 0), .{ 0.4, 0.4, 0.4, 0.5 });
    }

    const shot_width: u32 = 1280;
    const shot_height: u32 = 720;
    const frames: usize = 30;
    const repetitions: usize = 5;

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // ── What this bench proves whatever else the machine was doing ──────────
    //
    // Asserted FIRST and unconditionally. A gate that only ever asserts a clock
    // has nothing left when the clock is untrustworthy — which, on this
    // machine, is whenever a second worktree is building.
    const facts = try measureFacts(&renderer, device, &world, camera, &batch, shot_width, shot_height);
    if (!overlayFactsOk(facts)) {
        std.debug.print(
            "overlay facts: {d} vertices, {d}/{d} pixels changed, {d} vs {d} allocations a frame\n",
            .{ facts.vertices, facts.drawn_pixels, facts.total_pixels, facts.baseline_allocations, facts.overlay_allocations },
        );
    }
    try std.testing.expect(overlayFactsOk(facts));
    // …and the fixture really is the ten-gizmo batch the cost claim is about.
    try std.testing.expectEqual(@as(usize, 3200), facts.vertices);

    // A software adapter renders two orders of magnitude slower than a GPU, so
    // three hundred frames of it would cost minutes to produce a number that
    // says nothing about the overlay. The counts above are what this test is on
    // such a machine — and they are a real test, not a skip.
    if (isSoftwareAdapter(device)) {
        std.debug.print("overlay timing: software (CPU) adapter; the counts above are this test here\n", .{});
        return;
    }

    // **Relative, and the minimum of several runs.** An absolute wall-clock
    // bound in a unit test is the flakiest thing there is: this machine runs
    // several builds at once, and a 0.03 ms pass has been measured at 0.21 ms
    // simply because three compilers were competing for the GPU. So: alternate
    // baseline and overlay inside one loop (drift hits both equally), keep the
    // FASTEST of each (interference can only ever make a run slower, never
    // faster), and assert the two bounds a regression would blow through —
    // never the measured number, which lives in the printout instead. Best-of-five is this file's version of
    // `chrome_tests.expectUnderBudget`'s second opinion, paid for up front.
    var baseline_ms: f64 = std.math.inf(f64);
    var overlay_ms: f64 = std.math.inf(f64);
    var repetition: usize = 0;
    while (repetition < repetitions) : (repetition += 1) {
        baseline_ms = @min(baseline_ms, try timeFrames(allocator, &renderer, device, &world, camera, null, shot_width, shot_height, frames));
        overlay_ms = @min(overlay_ms, try timeFrames(allocator, &renderer, device, &world, camera, &batch, shot_width, shot_height, frames));
    }
    const delta_ms = overlay_ms - baseline_ms;
    // **Always measured, always printed** — the number is evidence even where
    // the verdict is not.
    std.debug.print(
        "overlay: {d:.3} ms/frame baseline, {d:.3} ms/frame with {d} vertices (delta {d:.3} ms; best of {d} x {d} frames)\n",
        .{ baseline_ms, overlay_ms, facts.vertices, delta_ms, repetitions, frames },
    );

    // ── The budget, only where a wall clock is evidence ─────────────────────
    const verdict = clockTrust();
    if (!verdict.trusted()) {
        std.debug.print(
            "overlay budget not asserted: {s} (delta {d:.3} ms against {d:.3} ms)\n",
            .{ verdict.why, delta_ms, delta_budget_ms },
        );
        return;
    }
    // One bound, far past what any load adds to a passing overlay; work the
    // counts cannot see, a frame's worth added every frame, still crosses it.
    try std.testing.expect(delta_ms < delta_budget_ms);
}

/// The most the overlay pass may add to a 1280×720 frame, in milliseconds:
/// ten times the most it has been seen to add on a machine busy with other
/// runs.
const delta_budget_ms: f64 = 7.5;
/// Frames per arm when counting allocations. A count needs a handful, not
/// thirty: it is the same on every one of them or the bug is elsewhere.
const counted_frames: usize = 5;

/// **What the overlay bench proves whatever the machine was doing.**
///
/// Every field is a COUNT, so it is identical on a quiet machine, on a loaded
/// one and on a shared CI runner — which is exactly what the wall clock is not.
const Facts = struct {
    /// Vertices in the timed batch (`lines` + `triangles`).
    vertices: usize,
    /// Pixels the overlay changed in one frame…
    drawn_pixels: usize,
    /// …out of this many.
    total_pixels: usize,
    /// Heap allocations over `counted_frames` frames with no overlay…
    baseline_allocations: usize,
    /// …and with the batch installed.
    overlay_allocations: usize,
};

/// **The rule the counts have to satisfy**, pure so a test can hand it both
/// answers (`the overlay budget is gated on the clock…`).
///
///  * **the overlay actually drew.** A timing of a pass that put nothing on the
///    screen measures nothing, and both bounds above would sail through with
///    the batch silently dropped — the cheapest overlay is one that is broken.
///  * **and it is an OVERLAY, not a repaint.** Covering the frame would make
///    the pass expensive for an honest reason and hide a real regression behind
///    it.
///  * **it allocates nothing per frame.** "A per-vertex allocation" is one of
///    the three regressions the wall-clock bounds exist to catch, and it is the
///    one catchable by counting: a frame's only allocation is the readback
///    buffer, with the batch installed or without it.
fn overlayFactsOk(facts: Facts) bool {
    if (facts.vertices == 0) return false;
    if (facts.total_pixels == 0) return false;
    if (facts.drawn_pixels == 0) return false;
    if (facts.drawn_pixels >= facts.total_pixels) return false;
    return facts.overlay_allocations == facts.baseline_allocations;
}

/// **Whether the wall clock here may be turned into a pass or a fail** — and,
/// when it may not, which variable said so.
///
/// The reason is carried rather than looked up afterwards because two different
/// variables map onto the same `bench.TimingTrust` value: asking the enum why
/// it is `.untrusted_disabled` gets "ZIGAME_NO_PERF_ASSERTS is set" even when
/// what was set is `ZIGAME_BUSY`, and a skipped assertion that names the wrong
/// variable sends the next person looking in the wrong place.
const Verdict = struct {
    trust: bench.TimingTrust,
    /// Empty when trusted; one line naming the variable otherwise.
    why: []const u8,

    fn trusted(self: Verdict) bool {
        return self.trust == .trusted;
    }
};

/// What a stream running work in parallel is told to set.
const busy_reason = "the machine is busy (ZIGAME_BUSY)";

/// The rule, pure, so the gate below can hand it every case rather than only
/// the one this machine happens to be in.
///
/// `bench.timingTrust` already knows about CI and about the explicit opt-out;
/// `busy` adds the case that bit this bound — **another build on the same
/// machine**. A parallel `test:all` in a second worktree stalled the delta past
/// its budget on 2026-09-05, on code that was well under it before and after,
/// and a perf assertion that fires at random is worse than no perf assertion
/// because people learn to re-run it.
fn verdictFor(busy: bool, base: bench.TimingTrust) Verdict {
    if (busy) return .{ .trust = .untrusted_disabled, .why = busy_reason };
    return .{ .trust = base, .why = base.reason() };
}

/// True when `ZIGAME_BUSY` exists and is neither empty nor `0`/`false`.
fn busyIsSet() bool {
    const raw = std.c.getenv("ZIGAME_BUSY") orelse return false;
    const text = std.mem.span(raw);
    if (text.len == 0) return false;
    if (std.mem.eql(u8, text, "0")) return false;
    return !std.ascii.eqlIgnoreCase(text, "false");
}

/// ⚠ `chrome_tests.clockTrust` is the same rule for the editor's glass budget.
/// They are deliberately two copies until `ZIGAME_BUSY` earns a home in
/// `bench.timingTrust` itself, which is the harness's file to change — and that
/// copy still reports `ZIGAME_NO_PERF_ASSERTS` for a busy machine, which is the
/// mix-up `Verdict` exists to avoid.
fn clockTrust() Verdict {
    return verdictFor(busyIsSet(), bench.timingTrust());
}

test "the overlay budget is gated on the clock; the counts never are" {
    // **The gate itself, as a test.** The two wall-clock bounds are skipped
    // whenever the clock is not evidence — on CI, with the explicit opt-out,
    // with `ZIGAME_BUSY` and on a software adapter — and `overlayFactsOk` is
    // asserted in every one of those cases, because a count does not care what
    // else the machine was doing.
    try std.testing.expect(verdictFor(false, .trusted).trusted());
    for ([_]bench.TimingTrust{ .untrusted_ci, .untrusted_disabled }) |untrusted| {
        const verdict = verdictFor(false, untrusted);
        try std.testing.expect(!verdict.trusted());
        // …and each one says why, so a skipped assertion is never silent.
        try std.testing.expect(verdict.why.len > 0);
    }
    // A busy machine is untrusted even where the environment says nothing…
    const busy = verdictFor(true, .trusted);
    try std.testing.expect(!busy.trusted());
    // …and it says so by NAME: the enum alone would blame the wrong variable.
    try std.testing.expectEqualStrings(busy_reason, busy.why);
    try std.testing.expect(!std.mem.eql(u8, busy.why, bench.TimingTrust.untrusted_disabled.reason()));

    // The count rule can say yes, whatever the clock says. These are the real
    // numbers this file measures at 1280×720.
    const measured: Facts = .{
        .vertices = 3200,
        .drawn_pixels = 95_403,
        .total_pixels = 921_600,
        .baseline_allocations = 5,
        .overlay_allocations = 5,
    };
    try std.testing.expect(overlayFactsOk(measured));

    // …and it can say no, once for each thing it is there to catch.
    var dropped = measured; // the batch never reached the pass
    dropped.drawn_pixels = 0;
    try std.testing.expect(!overlayFactsOk(dropped));

    var repaint = measured; // an "overlay" that covered the frame
    repaint.drawn_pixels = repaint.total_pixels;
    try std.testing.expect(!overlayFactsOk(repaint));

    var per_vertex = measured; // one allocation per frame more than the baseline
    per_vertex.overlay_allocations = measured.baseline_allocations + counted_frames;
    try std.testing.expect(!overlayFactsOk(per_vertex));

    var empty = measured; // a fixture that timed nothing
    empty.vertices = 0;
    try std.testing.expect(!overlayFactsOk(empty));
}

/// True when the headless device fell back to a CPU adapter (`lavapipe`,
/// WARP, `llvmpipe`): correct, and far too slow for a timing assertion.
fn isSoftwareAdapter(device: *headless.HeadlessDevice) bool {
    var info: wgpu.WGPUAdapterInfo = .{};
    if (wgpu.wgpuAdapterGetInfo(device.adapter, &info) != wgpu.WGPUStatus_Success) return false;
    defer wgpu.wgpuAdapterInfoFreeMembers(info);
    return info.adapterType == wgpu.WGPUAdapterType_CPU;
}

/// **An `std.mem.Allocator` that counts the allocations made through it** and
/// otherwise gets out of the way, so "does the overlay allocate per frame" is
/// answered by a number rather than by a stopwatch.
const CountingAllocator = struct {
    inner: std.mem.Allocator,
    allocations: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = countedAlloc,
        .resize = countedResize,
        .remap = countedRemap,
        .free = countedFree,
    };

    fn countedAlloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.inner.rawAlloc(len, alignment, return_address);
    }

    fn countedResize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawResize(memory, alignment, new_len, return_address);
    }

    fn countedRemap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawRemap(memory, alignment, new_len, return_address);
    }

    fn countedFree(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.inner.rawFree(memory, alignment, return_address);
    }

    fn interface(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

/// Render both arms and read off everything about them that is a count.
///
/// Both arms are warmed first, so the pipelines and textures the FIRST frame
/// creates are not counted as a per-frame allocation of whichever arm went
/// first.
fn measureFacts(
    renderer: *world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    world: *const World,
    camera: world_renderer.EntityCamera,
    batch: *const Batch,
    view_width: u32,
    view_height: u32,
) !Facts {
    const arms = [_]?*const Batch{ null, batch };
    var counting: CountingAllocator = .{ .inner = allocator };
    const counted = counting.interface();

    for (arms) |arm| {
        renderer.overlay_batch = arm;
        const warm = try headless.renderToPixels(counted, renderer, device.instance, world, camera.camera(), view_width, view_height, 0, null);
        counted.free(warm);
    }

    // The last frame of each arm is kept, so the pixel comparison costs no
    // extra renders.
    var kept: [2][]u8 = .{ &.{}, &.{} };
    defer for (kept) |pixels| if (pixels.len > 0) allocator.free(pixels);
    var per_arm: [2]usize = .{ 0, 0 };
    for (arms, 0..) |arm, arm_index| {
        renderer.overlay_batch = arm;
        const before = counting.allocations;
        var frame: usize = 0;
        while (frame < counted_frames) : (frame += 1) {
            const pixels = try headless.renderToPixels(counted, renderer, device.instance, world, camera.camera(), view_width, view_height, 0, null);
            if (frame + 1 == counted_frames) {
                // Out of the counted allocator's books before it is kept, so
                // the deferred free above is the plain testing allocator's.
                kept[arm_index] = try allocator.dupe(u8, pixels);
            }
            counted.free(pixels);
        }
        per_arm[arm_index] = counting.allocations - before;
    }

    var drawn_pixels: usize = 0;
    var offset: usize = 0;
    while (offset + 4 <= kept[0].len) : (offset += 4) {
        if (!std.mem.eql(u8, kept[0][offset .. offset + 4], kept[1][offset .. offset + 4])) drawn_pixels += 1;
    }

    return .{
        .vertices = batch.lines.items.len + batch.triangles.items.len,
        .drawn_pixels = drawn_pixels,
        .total_pixels = kept[0].len / 4,
        .baseline_allocations = per_arm[0],
        .overlay_allocations = per_arm[1],
    };
}

/// Mean milliseconds per `renderToPixels` (readback included) over `frames`,
/// after one warm-up frame that pays the pipeline/texture creation.
fn timeFrames(
    frame_allocator: std.mem.Allocator,
    renderer: *world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    world: *const World,
    camera: world_renderer.EntityCamera,
    batch: ?*const Batch,
    view_width: u32,
    view_height: u32,
    frames: usize,
) !f64 {
    renderer.overlay_batch = batch;
    const warm = try headless.renderToPixels(frame_allocator, renderer, device.instance, world, camera.camera(), view_width, view_height, 0, null);
    frame_allocator.free(warm);

    const clock = blocking_io.io();
    const start = std.Io.Timestamp.now(clock, .awake).toNanoseconds();
    var frame: usize = 0;
    while (frame < frames) : (frame += 1) {
        const pixels = try headless.renderToPixels(frame_allocator, renderer, device.instance, world, camera.camera(), view_width, view_height, 0, null);
        frame_allocator.free(pixels);
    }
    const end = std.Io.Timestamp.now(clock, .awake).toNanoseconds();
    const elapsed_ns: f64 = @floatFromInt(@as(i64, @intCast(end - start)));
    return elapsed_ns / @as(f64, @floatFromInt(frames)) / std.time.ns_per_ms;
}
