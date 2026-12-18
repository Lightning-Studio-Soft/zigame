//! **A frosted scrim under the sheets** (docs/EDITOR.md → "Sheets"): Settings,
//! and every other sheet over the picture, sits on the picture blurred under a
//! dim, which fades in with the sheet and out after it; under reduced
//! transparency the dim alone. Rendered on the GPU and read back: a scrim is
//! a look, and only pixels say whether it frosts.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_dvui = @import("theme_dvui.zig");
const settings_sheet = @import("settings_sheet.zig");
const preview_sheets = @import("preview_sheets.zig");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const ui_dump = @import("ui_dump.zig");
const Fixture = @import("settings_scroll_tests.zig").Fixture;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// White bars on black behind a scrim, the sharpest edges there are.
const Bars = struct {
    const stage: dvui.Rect = .{ .x = 0, .y = 0, .w = 480, .h = 240 };
    const bar_w: f32 = 80;
    /// The capture is what reduced transparency turns off: a scene with no
    /// rect has none, exactly as the preview's has none then.
    frosted: bool,

    pub fn draw(self: *Bars) void {
        var plan = ds.glassScene(@src()).witness(1);
        if (self.frosted) plan = plan.rect(stage);
        const scene = plan.begin();
        var page = dvui.box(@src(), .{}, .{ .rect = stage, .background = true, .color_fill = .{ .color = .black } });
        for (0..3) |index| {
            var bar = dvui.box(@src(), .{}, .{
                .id_extra = index,
                .rect = .{ .x = @as(f32, @floatFromInt(index)) * 2 * bar_w + bar_w, .y = 0, .w = bar_w, .h = stage.h },
                .background = true,
                .color_fill = .{ .color = .white },
            });
            bar.deinit();
        }
        page.deinit();
        _ = ds.scrim(@src()).rect(stage).scene(scene).draw();
        scene.end();
    }
};

/// The steepest step between neighbouring pixels along row `row`, over the
/// row's whole range: 1 for an edge as sharp as a pixel, small for a blurred
/// one. Also the range itself (0-765).
fn edgeSharpness(pixels: []const u8, width: u32, row: u32, from: u32, to: u32) struct { sharpness: f32, range: u32 } {
    var lowest: u32 = std.math.maxInt(u32);
    var highest: u32 = 0;
    var steepest: u32 = 0;
    var previous: ?u32 = null;
    for (from..to) |column| {
        const at = (row * width + @as(u32, @intCast(column))) * 4;
        const level: u32 = @as(u32, pixels[at]) + pixels[at + 1] + pixels[at + 2];
        lowest = @min(lowest, level);
        highest = @max(highest, level);
        if (previous) |before| steepest = @max(steepest, if (level > before) level - before else before - level);
        previous = level;
    }
    const range = highest -| lowest;
    if (range == 0) return .{ .sharpness = 0, .range = 0 };
    return .{ .sharpness = @as(f32, @floatFromInt(steepest)) / @as(f32, @floatFromInt(range)), .range = range };
}

/// One frame drawn and read back, the window's pixels; the caller frees them.
fn drawnPixels(harness: *harness_mod.Harness, fixture: *Fixture) ![]u8 {
    try harness.open();
    fixture.draw();
    try harness.close();
    return headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
}

/// How light the pixel at `point` is: its three channels summed, 0-765.
fn levelAt(pixels: []const u8, width: u32, point: dvui.Point.Physical) u32 {
    const column: u32 = @intFromFloat(point.x);
    const row: u32 = @intFromFloat(point.y);
    const at = (row * width + column) * 4;
    return @as(u32, pixels[at]) + pixels[at + 1] + pixels[at + 2];
}

test "behind a frosted scrim the edges are softened; behind the solid one (reduced transparency) they are not" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const width: u32 = @intFromFloat(Bars.stage.w * scale);
        const height: u32 = @intFromFloat(Bars.stage.h * scale);
        var results: [2]struct { sharpness: f32, range: u32 } = undefined;
        for ([_]bool{ true, false }, 0..) |frosted, arm| {
            var harness = try harness_mod.openShared(allocator, width, height);
            defer harness.deinit();
            harness.scale = scale;
            var body: Bars = .{ .frosted = frosted };
            // More frames than a capture's first probes (`BlurBackdrop`'s
            // `probe_captures`, 8): a probed capture that reads back empty is
            // thrown away, and this backend's readback can run before the
            // frame that drew the capture is submitted.
            try harness.settle(&body, 16);
            const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
            defer allocator.free(pixels);
            const found = edgeSharpness(pixels, width, height / 2, 0, width);
            results[arm] = .{ .sharpness = found.sharpness, .range = found.range };
            var name_buffer: [96]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, ".zig-cache/ui-review/scrim-bars-{s}@{d}.png", .{ if (frosted) "frosted" else "solid", scale });
            try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = width, .height = height }, name);
        }
        const soft = results[0];
        const hard = results[1];
        std.debug.print("scrim bars @{d}: frosted sharpness {d:.2} range {d}; solid sharpness {d:.2} range {d}\n", .{ scale, soft.sharpness, soft.range, hard.sharpness, hard.range });
        // Solid: a bar still ends within a pixel or two, darkened.
        try expect(hard.sharpness > 0.45);
        try expect(hard.range > 300 and hard.range < 700);
        // Frosted: the same edge spreads over many pixels, and the bars still
        // show through (a blur, not a wash).
        try expect(soft.sharpness < 0.2);
        try expect(soft.range > 60);
    }
}

test "the Settings sheet sits on a scrim over the picture it covers, which fades out after it closes" {
    defer theme_dvui.setBackdropCapture(null);
    for ([_]bool{ true, false }) |frosted| {
        theme_dvui.setBackdropCapture(frosted);
        var harness = try harness_mod.openShared(allocator, 1400, 900);
        defer harness.deinit();
        harness.scale = 1.75;
        // Frames 1/60 s apart, so the fade is counted in frames, not in how
        // fast this machine draws them.
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        // No sheet, no scrim.
        try expect(harness.window().tags.get(preview_sheets.scrim_tag) == null);
        // The picture with nothing over it, to hold the scrim against below.
        const bare = try drawnPixels(&harness, &fixture);
        defer allocator.free(bare);

        fixture.preview.openSettings();
        try fixture.settle(24);
        const scrim = harness.window().tags.get(preview_sheets.scrim_tag) orelse return error.NoScrim;
        const sheet = harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
        try expect(scrim.visible);
        // It covers the whole sheet and more: the picture around it.
        try expect(scrim.rect.contains(sheet.rect.topLeft()) and scrim.rect.contains(sheet.rect.bottomRight()));
        try expect(scrim.rect.w > sheet.rect.w and scrim.rect.h > sheet.rect.h);
        // It never takes the pointer: beside the sheet, the window under it is
        // the one that is there with no scrim at all (checked below).
        const beside: dvui.Point.Physical = .{ .x = scrim.rect.x + 4, .y = scrim.rect.y + scrim.rect.h / 2 };
        try expect(!sheet.rect.contains(beside));
        const under_scrim = harness.window().subwindows.windowFor(beside);

        {
            const pixels = try drawnPixels(&harness, &fixture);
            defer allocator.free(pixels);
            // For a person to look at (`.zig-cache/ui-review/`).
            try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, if (frosted) ".zig-cache/ui-review/settings-scrim-frosted.png" else ".zig-cache/ui-review/settings-scrim-solid.png");
            // A dim over the picture, so never lighter than the picture
            // itself. Here the preview has no rendered picture yet: a capture
            // holding only what is drawn over transparent pixels (the
            // placeholder's words, the frame's hairline) blurs out into an
            // even light grey, a veil where the view should be.
            const before = levelAt(bare, harness.width, beside);
            const after = levelAt(pixels, harness.width, beside);
            std.debug.print("scrim beside the sheet ({s}): {d} over a picture of {d}\n", .{ if (frosted) "frosted" else "solid", after, before });
            try expect(after <= before + 24);
        }

        // Closed, it fades: still there a frame later, gone once the fade
        // (the design system's `motion.normal`, 200 ms) has run.
        fixture.preview.settings_sheet.open = false;
        try fixture.settle(1);
        try expect(harness.window().tags.get(preview_sheets.scrim_tag) != null);
        try fixture.settle(30);
        try expect(harness.window().tags.get(preview_sheets.scrim_tag) == null);
        try std.testing.expectEqual(harness.window().subwindows.windowFor(beside), under_scrim);
    }
}
