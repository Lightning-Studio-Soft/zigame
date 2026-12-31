//! **The perf overlay**: its numbers are
//! the session's, its budget presets are the `set_perf_settings` op and one
//! direct edit, its close button closes it, it measures clean at 1.0 and 1.75,
//! and it looks like `tests/ui/perf_overlay@1.75.png`.
//!
//! Driven through the whole shell with a real mouse, over the fixture's slow
//! scene on its virtual Lua clock (`perf_test_fixture.zig`), so every number
//! and every pixel of the graph is the same on any machine.
const std = @import("std");
const wgpu = @import("wgpu");
const reference_picture = @import("../gpu/reference_picture.zig");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const preview_pane = @import("preview_pane.zig");
const ui_dump = @import("ui_dump.zig");
const png_fixture = @import("../image/png_fixture.zig");
const blocking_io = @import("../util/blocking_io.zig");
const harness = @import("../harness/harness.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn openFixture(scale: f32) !*Fixture {
    return Fixture.open(scale, true) catch |err| switch (err) {
        error.NoGpu => error.SkipZigTest,
        else => err,
    };
}

/// Open the overlay, play the slow scene for `frames`, pause it.
fn playSlow(fixture: *Fixture, frames: usize) !void {
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(frames);
    try fixture.clickTag(preview_pane.Tool.pause.tagName().?);
    // Off the chip, so no tooltip is up in the frame that is measured.
    try fixture.hoverPicture();
    try fixture.settle(8);
}

test "the overlay's numbers are Session.timings and the perf monitor's" {
    const fixture = try openFixture(1);
    defer fixture.deinit();
    try playSlow(fixture, 90);

    const model = perf_overlay.modelOf(fixture.session);
    const timings = &fixture.session.timings;
    try expectEqual(timings.frames, model.frames);
    try expectEqual(timings.frameMs(), model.frame_ms);
    try expectEqual(timings.worstFrameMs(), model.worst_ms);
    try expectEqual(timings.entities, model.entities);
    try expectEqual(timings.allocationsPerFrame(), model.allocations_per_frame);
    try expectEqual(fixture.session.counting.live_bytes, model.memory_bytes);
    try expectEqual(fixture.session.perf.overInWindow(), model.over);
    for (model.rows, harness.perf.display_order) |row, system| {
        try expectEqual(system, row.system);
        try expectEqual(timings.msPerFrame(system), row.avg_ms);
        try expectEqual(fixture.session.perf.latest().?.systemMs(system), row.last_ms);
    }
    try expect(model.overNow());

    // …and what is DRAWN is those numbers: every row's two cells, the counts.
    var dump = try fixture.capture();
    defer dump.deinit();
    var buffer: [24]u8 = undefined;
    inline for (harness.perf.display_order) |system| {
        const average = perf_fixture.tagged(&dump, perf_overlay.averageTag(system)) orelse return error.NoRow;
        try expectEqualStrings(perf_overlay.formatMs(&buffer, timings.msPerFrame(system)), average.text);
        const latest = perf_fixture.tagged(&dump, perf_overlay.latestTag(system)) orelse return error.NoRow;
        try expectEqualStrings(perf_overlay.formatMs(&buffer, fixture.session.perf.latest().?.systemMs(system)), latest.text);
    }
    var count_buffers: [perf_overlay.count_lines][64]u8 = undefined;
    const counts = perf_overlay.formatCounts(&count_buffers, &perf_overlay.modelOf(fixture.session));
    for (perf_overlay.counts_tags, counts) |tag, text| {
        const line = perf_fixture.tagged(&dump, tag) orelse return error.NoCounts;
        try expectEqualStrings(text, line.text);
    }
}

test "a budget preset saves the budget through the op, as one direct edit" {
    const fixture = try openFixture(1.75);
    defer fixture.deinit();
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(perf_overlay.presets[0].tag);
    try std.testing.expectApproxEqAbs(@as(f64, 33.3), fixture.session.perf.budget_ms, 1e-9);
    const manifest = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "33.3") != null);
    const edits = &fixture.run.scene.preview.direct_edits;
    try expectEqualStrings("Frame budget 33.3 ms", edits.get(0) orelse return error.NoEdit);
    // The current preset is marked and pressing it again changes nothing.
    const recorded = edits.total;
    try fixture.clickTag(perf_overlay.presets[0].tag);
    try expectEqual(recorded, edits.total);
}

test "the close button closes the overlay" {
    const fixture = try openFixture(1);
    defer fixture.deinit();
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try expect(fixture.run.scene.preview.perf_overlay.open);
    try fixture.clickTag(perf_overlay.close_tag);
    try expect(!fixture.run.scene.preview.perf_overlay.open);
}

test "the overlay is sized to its content and measures clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = try openFixture(scale);
        defer fixture.deinit();
        try playSlow(fixture, 70);
        var dump = try fixture.capture();
        defer dump.deinit();
        const panel = perf_fixture.tagged(&dump, perf_overlay.panel_tag) orelse return error.NoOverlay;
        try std.testing.expectApproxEqAbs(perf_overlay.panelHeight(scale), panel.border.h, 0.01);
        try std.testing.expectApproxEqAbs(perf_overlay.panel_width, panel.border.w, 0.01);
        try perf_fixture.expectPageLook(&dump, scale, .{ .at_edge = &.{perf_overlay.summary_tag}, .paragraphs = &.{perf_overlay.summary_tag} });
    }
}

test "the overlay looks like its fixture" {
    const fixture = try openFixture(1.75);
    defer fixture.deinit();
    try playSlow(fixture, 90);
    fixture.harness().drawn = true;
    try fixture.settle(2);
    var dump = try fixture.capture();
    defer dump.deinit();
    const panel = perf_fixture.tagged(&dump, perf_overlay.panel_tag) orelse return error.NoOverlay;
    const run_harness = fixture.harness();
    const full = try run_harness.readback(allocator);
    defer allocator.free(full);
    var shot = try cropTo(full, run_harness.width, run_harness.height, panel.physical);
    defer shot.deinit(allocator);
    // All but the draws are blank in the picture: the GPU's time is this
    // machine's, the memory lines move with every new component and every Lua
    // table, and the allocations a frame with whatever the engine makes once as
    // a run starts. "the overlay's numbers are ..." asserts their text exactly.
    for (perf_overlay.counts_tags[1..]) |tag| {
        const line = perf_fixture.tagged(&dump, tag) orelse return error.NoCounts;
        maskRect(shot.pixels, shot.width, shot.height, relativeTo(line.physical, panel.physical));
    }
    try reference_picture.expect(.ui, "perf_overlay@1.75", shot.picture());
}

/// `pixels` (RGBA8, `width` wide) cut to `rect`, clamped to the image.
fn cropTo(pixels: []const u8, width: u32, height: u32, rect: @import("ui_lint.zig").Rect) !ui_dump.Shot {
    const left: u32 = @intFromFloat(@max(0, @round(rect.x)));
    const top: u32 = @intFromFloat(@max(0, @round(rect.y)));
    const right: u32 = @min(width, @as(u32, @intFromFloat(@max(0, @round(rect.x + rect.w)))));
    const bottom: u32 = @min(height, @as(u32, @intFromFloat(@max(0, @round(rect.y + rect.h)))));
    if (right <= left or bottom <= top) return error.EmptyCrop;
    const out_width = right - left;
    const out_height = bottom - top;
    const out = try allocator.alloc(u8, @as(usize, out_width) * out_height * 4);
    for (0..out_height) |row| {
        const source = ((top + row) * width + left) * 4;
        @memcpy(out[row * out_width * 4 ..][0 .. out_width * 4], pixels[source..][0 .. out_width * 4]);
    }
    return .{ .pixels = out, .width = out_width, .height = out_height };
}

/// `rect` moved into the coordinates of a crop that starts at `origin`.
fn relativeTo(rect: @import("ui_lint.zig").Rect, origin: @import("ui_lint.zig").Rect) @import("ui_lint.zig").Rect {
    return .{ .x = rect.x - origin.x, .y = rect.y - origin.y, .w = rect.w, .h = rect.h };
}

/// Paint `rect` (clamped to the image) transparent black in `pixels`, so a number that
/// is asserted as text elsewhere does not decide whether the picture matches.
fn maskRect(pixels: []u8, width: u32, height: u32, rect: @import("ui_lint.zig").Rect) void {
    const left: u32 = @min(width, @as(u32, @intFromFloat(@max(0, @floor(rect.x)))));
    const top: u32 = @min(height, @as(u32, @intFromFloat(@max(0, @floor(rect.y)))));
    const right: u32 = @min(width, @as(u32, @intFromFloat(@max(0, @ceil(rect.x + rect.w)))));
    const bottom: u32 = @min(height, @as(u32, @intFromFloat(@max(0, @ceil(rect.y + rect.h)))));
    if (right <= left or bottom <= top) return;
    for (top..bottom) |row| {
        @memset(pixels[(row * width + left) * 4 ..][0 .. (right - left) * 4], 0);
    }
}

test "the panel grows with its page at once, and gets shorter when less has been enough for a while" {
    const Fit = perf_overlay.Fit;
    var fit: Fit = .{ .at_once = 0 };
    for ([_]f32{ 200, 260 }) |needed| {
        fit.take(needed, 400);
        try expectEqual(needed, fit.height);
    }
    // Numbers that change every second do not make it jump.
    for (0..Fit.patience - 1) |_| fit.take(180, 400);
    fit.take(255, 400);
    fit.take(260, 400);
    for (0..Fit.patience) |_| {
        fit.take(180, 400);
        try expectEqual(260, fit.height);
        try expectEqual(260, fit.seen);
    }
    fit.take(180, 400);
    try expectEqual(180, fit.height);
    // What was pressed is waited for by nobody.
    fit.take(260, 400);
    fit.followAtOnce();
    fit.take(180, 400);
    try expectEqual(180, fit.height);
    // With a page that is longer than the room it ends under a whole line.
    fit.whole = 390;
    fit.take(900, 400);
    try expectEqual(390, fit.height);
    try expectEqual(390, fit.seen);
    // A line less is not a jump either, and no half line is seen meanwhile.
    fit.at_once = 0;
    fit.whole = 374;
    fit.take(900, 400);
    try expectEqual(390, fit.height);
    try expectEqual(374, fit.seen);
    // A window made smaller is not waited for.
    fit.take(900, 300);
    try expectEqual(300, fit.height);
    try expectEqual(300, fit.seen);
}

test "the summary line says what the newest frame cost against the line" {
    var model = std.mem.zeroes(perf_overlay.Model);
    model.budget_ms = 16.6;
    var buffer: [96]u8 = undefined;
    try expectEqualStrings("budget 16.6 ms · press Play to measure", perf_overlay.formatSummary(&buffer, &model));
    model.frames = 300;
    model.last_cost_ms = 21.34;
    model.over = 60;
    model.window = 60;
    try expectEqualStrings("21.3 ms · budget 16.6 · 60/60 over", perf_overlay.formatSummary(&buffer, &model));
    try expect(model.overNow());
    model.last_cost_ms = 4;
    try expect(!model.overNow());
    _ = blocking_io;
}

test "a heap size reads in kilobytes under a megabyte and megabytes above" {
    var buffer: [16]u8 = undefined;
    try expectEqualStrings("0 KB", perf_overlay.formatBytes(&buffer, 0));
    try expectEqualStrings("38 KB", perf_overlay.formatBytes(&buffer, 38 * 1024 + 100));
    try expectEqualStrings("1024 KB", perf_overlay.formatBytes(&buffer, 1024 * 1024 - 1));
    try expectEqualStrings("3.2 MB", perf_overlay.formatBytes(&buffer, 3 * 1024 * 1024 + 210 * 1024));
}

test "the GPU lines: the frame's time, then the costliest passes, timed only while the panel is open" {
    const fixture = try openFixture(1);
    defer fixture.deinit();

    // The shell with its real picture. Closed, nobody asked: no frame is timed.
    fixture.run.scene.live_preview = true;
    try fixture.settle(8);
    try expectEqual(@as(u64, 0), fixture.session.gpu_timings.frames);
    var model = perf_overlay.modelOf(fixture.session);
    var buffers: [perf_overlay.count_lines][64]u8 = undefined;
    var lines = perf_overlay.formatCounts(&buffers, &model);
    try expectEqualStrings("GPU time: not measured", lines[perf_overlay.first_gpu_line]);
    try expectEqualStrings("", lines[perf_overlay.first_gpu_line + 1]);

    // Noted, but the GPU gave no time for it: not a frame of 0.00 ms.
    var lost = harness.gpu_timings.Frame{};
    lost.add(.of("main"), null, 0);
    fixture.session.gpu_timings.note(&lost);
    model = perf_overlay.modelOf(fixture.session);
    lines = perf_overlay.formatCounts(&buffers, &model);
    try expectEqualStrings("GPU time: not measured", lines[perf_overlay.first_gpu_line]);
    try expectEqualStrings("", lines[perf_overlay.first_gpu_line + 1]);

    // Numbers given, so the words are exact on every machine.
    var frame = harness.gpu_timings.Frame{ .span_ns = 8_310_000 };
    frame.add(.of("sun_shadow"), 500_000, 0);
    frame.add(.of("main"), 4_100_000, 0);
    frame.add(.of("composite"), 1_020_000, 0);
    fixture.session.gpu_timings.note(&frame);
    model = perf_overlay.modelOf(fixture.session);
    lines = perf_overlay.formatCounts(&buffers, &model);
    try expectEqualStrings("GPU 8.31 ms · 3 passes", lines[perf_overlay.first_gpu_line]);
    try expectEqualStrings("main 4.10 · composite 1.02", lines[perf_overlay.first_gpu_line + 1]);
    try expectEqualStrings("sun_shadow 0.50", lines[perf_overlay.first_gpu_line + 2]);
    fixture.session.gpu_timings.reset();

    // Open: the preview's own frames are timed, where the GPU can.
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.settle(4);
    _ = wgpu.wgpuDevicePoll(fixture.harness().device.device, 1, null);
    try fixture.settle(2);
    const can = wgpu.wgpuDeviceHasFeature(fixture.harness().device.device, wgpu.WGPUFeatureName_TimestampQuery) != 0;
    try expectEqual(can, fixture.session.gpu_timings.frames > 0);
}

test "the memory lines: the total against the budget, red over it, and where the memory is" {
    const fixture = try openFixture(1);
    defer fixture.deinit();
    try playSlow(fixture, 30);
    // From here the preview draws, and the tower wears a picture: what is held
    // is its renderer's word, not zero beside zero.
    const texels: [32 * 32 * 4]u8 = @splat(160);
    const picture = try png_fixture.encodeStored(allocator, 32, 32, &texels);
    defer allocator.free(picture);
    try fixture.session.project.writeFile("assets/wall.png", picture);
    try fixture.session.ops().setComponent(.{ .entity = fixture.tower, .component = "MeshRenderer", .fields_json = "{\"mesh\":\"cube\",\"material\":\"assets/wall.png\"}" });
    fixture.run.scene.live_preview = true;
    try fixture.settle(20);
    try expect(fixture.session.render_stats.texture_bytes > 0);
    try expect(fixture.session.render_stats.mesh_bytes > 0);

    // No budget: the total and a plain "no budget".
    var model = perf_overlay.modelOf(fixture.session);
    try expect(!model.overMemory());
    var buffers: [perf_overlay.count_lines][64]u8 = undefined;
    var lines = perf_overlay.formatCounts(&buffers, &model);
    try expect(std.mem.endsWith(u8, lines[perf_overlay.first_memory_line], "· no budget"));
    // The Memory page has a larger number, of everything: this one says whose
    // it is.
    try expect(std.mem.startsWith(u8, lines[perf_overlay.first_memory_line], "the game's own memory "));
    try expect(std.mem.startsWith(u8, lines[perf_overlay.first_memory_line + 1], "GPU: textures "));
    try expect(std.mem.startsWith(u8, lines[perf_overlay.first_memory_line + 2], "CPU: ECS "));
    // The preview's renderer reported what it holds with its render, and the
    // model is `perf_ops.memoryUsage`: the same numbers `get_perf` answers.
    try expectEqual(fixture.session.render_stats.texture_bytes, model.memory.of(.gpu_textures));
    try expectEqual(@as(u64, fixture.session.world.storageBytes()), model.memory.of(.ecs));
    try expectEqual(fixture.session.render_stats.mesh_bytes, model.memory.of(.meshes));
    // How the textures stand is that renderer's word too (`get_perf`'s
    // `textures`), within what the project gives them.
    const mb = 1024 * 1024;
    const textures = fixture.session.render_stats.textures orelse return error.NoTextureUse;
    try expectEqual(@as(u64, 2048 * mb), textures.budget_bytes);
    try expectEqual(fixture.session.render_stats.texture_bytes, textures.held_bytes);
    try fixture.session.ops().setRenderingSettings("{\"textures\":{\"budget_mb\":1536}}");
    try fixture.settle(2);
    try expectEqual(@as(u64, 1536 * mb), fixture.session.render_stats.textures.?.budget_bytes);

    // A budget smaller than what is held: over it, and the line says so.
    try fixture.session.ops().setPerfSettings("{\"memory_budget_mb\":16}");
    fixture.session.noteRender(.{ .texture_bytes = 64 * mb });
    model = perf_overlay.modelOf(fixture.session);
    try expect(model.overMemory());
    lines = perf_overlay.formatCounts(&buffers, &model);
    try expect(std.mem.endsWith(u8, lines[perf_overlay.first_memory_line], " of 16.0 MB"));
    try expect(std.mem.startsWith(u8, lines[perf_overlay.first_memory_line + 1], "GPU: textures 64.0 MB"));

    // …and what is drawn is that line.
    try fixture.settle(2);
    var dump = try fixture.capture();
    defer dump.deinit();
    const drawn = perf_fixture.tagged(&dump, perf_overlay.counts_tags[perf_overlay.first_memory_line]) orelse return error.NoMemoryLine;
    try expect(std.mem.endsWith(u8, drawn.text, " of 16.0 MB"));
    // The longest there is goes into its buffer.
    model.memory.bytes = @splat(400 << 30);
    model.memory_budget_bytes = 400 << 30;
    lines = perf_overlay.formatCounts(&buffers, &model);
    try expect(std.mem.endsWith(u8, lines[perf_overlay.first_memory_line], " of 409600.0 MB"));
}
