//! **The interface size and the theme** (`appearance.zig`, Phase 16):
//! the arithmetic, the file, and the two
//! halves that paint — dvui's window and the design system's tokens — driven
//! through a real dvui frame.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const appearance = @import("appearance.zig");
const settings = @import("settings.zig");
const theme_dvui = @import("theme_dvui.zig");
const layout = @import("layout.zig");
const harness_mod = @import("pane_test_harness.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the interface size stays between 80 and 200 per cent" {
    try expectEqual(@as(u16, 80), appearance.clampPercent(10));
    try expectEqual(@as(u16, 80), appearance.clampPercent(0));
    try expectEqual(@as(u16, 125), appearance.clampPercent(125));
    try expectEqual(@as(u16, 200), appearance.clampPercent(900));
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), appearance.factor(125), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), appearance.factor(65535), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), appearance.factor(1), 0.0001);
}

test "the + and − buttons step through the sheet's sizes and stop at the ends" {
    try expectEqual(@as(u16, 110), appearance.step(100, .larger));
    try expectEqual(@as(u16, 90), appearance.step(100, .smaller));
    try expectEqual(@as(u16, 200), appearance.step(200, .larger));
    try expectEqual(@as(u16, 80), appearance.step(80, .smaller));
    // A hand-edited size between two steps goes to the next one in the
    // direction asked, never past it.
    try expectEqual(@as(u16, 125), appearance.step(120, .larger));
    try expectEqual(@as(u16, 110), appearance.step(120, .smaller));
    // Walking up from the smallest visits every step once.
    var percent: u16 = appearance.min_ui_scale_percent;
    var visited: usize = 1;
    while (percent < appearance.max_ui_scale_percent) : (visited += 1) percent = appearance.step(percent, .larger);
    try expectEqual(appearance.ui_scale_steps.len, visited);
}

test "an editor.json from before Phase 16 opens at 100 %, the standard theme, crash reports off" {
    const old = try settings.parse(allocator, "{\"split_ratio\": 0.4, \"reduced_transparency\": true}");
    try expectEqual(@as(u16, 100), old.ui_scale_percent);
    try expectEqual(appearance.Theme.standard, old.theme);
    try expect(!old.crash_reports);
    // And the defaults of a fresh file are the same three answers.
    const fresh: settings.Settings = .{};
    try expectEqual(@as(u16, 100), fresh.ui_scale_percent);
    try expectEqual(appearance.Theme.standard, fresh.theme);
    try expect(!fresh.crash_reports);
}

test "the interface size, the theme and the crash-report switch round-trip, and a hand-edited size is clamped" {
    const original: settings.Settings = .{ .ui_scale_percent = 150, .theme = .high_contrast, .crash_reports = true };
    const json = try settings.encode(allocator, original);
    defer allocator.free(json);
    const back = try settings.parse(allocator, json);
    try expectEqual(@as(u16, 150), back.ui_scale_percent);
    try expectEqual(appearance.Theme.high_contrast, back.theme);
    try expect(back.crash_reports);
    try expectEqual(@as(u16, 200), (try settings.parse(allocator, "{\"ui_scale_percent\": 400}")).ui_scale_percent);
    try expectEqual(@as(u16, 80), (try settings.parse(allocator, "{\"ui_scale_percent\": 5}")).ui_scale_percent);
    const preferences = back.appearancePreferences();
    try expectEqual(@as(u16, 150), preferences.ui_scale_percent);
    try expectEqual(appearance.Theme.high_contrast, preferences.theme);
}

/// Draws nothing but a box that fills the window, so a frame has a layout.
const Empty = struct {
    width: f32 = 0,
    snapped: f32 = 0,
    pub fn draw(self: *Empty) void {
        var box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer box.deinit();
        self.width = dvui.windowRect().w;
        self.snapped = layout.snap(1);
    }
};

test "a bigger interface is a smaller logical window, and a snapped edge stays on a physical pixel" {
    var harness = try harness_mod.openShared(allocator, 1400, 860);
    defer harness.deinit();
    var body: Empty = .{};
    try harness.settle(&body, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 1400), body.width, 0.01);

    // What the frame loop does with the person's editor.json, between frames.
    _ = appearance.apply(harness.window(), .{ .ui_scale_percent = 150, .theme = .standard });
    defer appearance.forget();
    try harness.settle(&body, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), harness.naturalScale(), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1400.0 / 1.5), body.width, 0.01);
    // One logical pixel at 1.5 is 1.5 physical: `layout.snap` has to hand
    // back a length that is whole physical pixels at the NEW scale.
    const physical = body.snapped * 1.5;
    try std.testing.expectApproxEqAbs(@round(physical), physical, 0.001);

    // On a person's 1.75 display, 125 % is a natural scale of 2.1875.
    harness.scale = 1.75;
    _ = appearance.apply(harness.window(), .{ .ui_scale_percent = 125, .theme = .standard });
    try harness.settle(&body, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 2.1875), harness.naturalScale(), 0.0001);
    const at_owner = body.snapped * 2.1875;
    try std.testing.expectApproxEqAbs(@round(at_owner), at_owner, 0.001);
}

test "the high-contrast theme reaches the design system's tokens and dvui's own theme, and back" {
    var harness = try harness_mod.openShared(allocator, 640, 480);
    defer harness.deinit();
    defer {
        appearance.installTheme(harness.window(), .standard);
        appearance.forget();
    }
    try expect(appearance.apply(harness.window(), .{ .theme = .high_contrast }));
    try expectEqual(theme_dvui.high_contrast_tokens.surface_0, ds.tokens.current.surface_0);
    try expectEqual(theme_dvui.high_contrast_tokens.text_ghost, ds.tokens.current.text_ghost);
    // dvui's menus, dropdowns and focus rings read the WINDOW's theme.
    try expectEqual(theme_dvui.high_contrast_tokens.surface_0, harness.window().theme.fill);
    try expectEqual(theme_dvui.high_contrast_tokens.accent, harness.window().theme.focus);
    // A frame that asks for what is already there changes nothing.
    try expect(!appearance.apply(harness.window(), .{ .theme = .high_contrast }));
    try expect(appearance.apply(harness.window(), .{ .theme = .standard }));
    try expectEqual(theme_dvui.tokens.surface_0, ds.tokens.current.surface_0);
    try expectEqual(theme_dvui.tokens.surface_0, harness.window().theme.fill);
}

// ─── Settings → General, in a real frame ────────────────────────────────────

const settings_sheet = @import("settings_sheet.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

/// The preview pane over a sandbox project, with an editor settings store
/// that has no file behind it (so nothing on this machine is written) — and
/// the frame loop's one line about it, `appearance.apply`, after every frame.
const SheetFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    preview: preview_pane_mod.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    fn init(harness: *harness_mod.Harness) !SheetFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Access", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = ops_mod.Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *SheetFixture) void {
        self.preview.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *SheetFixture) void {
        self.preview.settings_store = &self.store;
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.ctx.now += ops_mod.Session.fixed_dt;
    }

    /// One frame, then what `game.runEditorWith` does before the next.
    fn frame(self: *SheetFixture) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
        _ = appearance.apply(self.harness.window(), self.store.current.appearancePreferences());
    }

    fn settle(self: *SheetFixture, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// Wheel the sheet down until `tag` is on screen: Accessibility and
    /// Privacy are the last sections of General, under the mix.
    fn reveal(self: *SheetFixture, tag: []const u8) !void {
        for (0..40) |_| {
            if (self.harness.window().tags.get(tag)) |found| {
                if (found.visible) return;
            }
            const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(-100);
            self.draw();
            try self.harness.close();
            _ = appearance.apply(self.harness.window(), self.store.current.appearancePreferences());
        }
        return error.TagNotVisible;
    }

    fn click(self: *SheetFixture, tag: []const u8) !void {
        try self.reveal(tag);
        // A wheel scroll glides on for a few frames; aim once it has stopped.
        try self.settle(4);
        const found = self.harness.window().tags.get(tag) orelse return error.TagNotFound;
        const middle = found.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        _ = appearance.apply(self.harness.window(), self.store.current.appearancePreferences());
        try self.settle(3);
    }
};

test "Settings → General: + makes the interface bigger, High contrast swaps the palette, the crash switch is off until pressed" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try SheetFixture.init(&harness);
    defer fixture.deinit();
    defer {
        appearance.installTheme(harness.window(), .standard);
        appearance.forget();
    }
    try fixture.settle(4);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try expect(!fixture.store.current.crash_reports);

    try fixture.click(settings_sheet.ui_larger_tag);
    try expectEqual(@as(u16, 110), fixture.store.current.ui_scale_percent);
    try std.testing.expectApproxEqAbs(@as(f32, 1.1), harness.naturalScale(), 0.0001);
    try fixture.click(settings_sheet.ui_smaller_tag);
    try fixture.click(settings_sheet.ui_smaller_tag);
    try expectEqual(@as(u16, 90), fixture.store.current.ui_scale_percent);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), harness.naturalScale(), 0.0001);

    try fixture.click(settings_sheet.high_contrast_tag);
    try expectEqual(appearance.Theme.high_contrast, fixture.store.current.theme);
    try expectEqual(theme_dvui.high_contrast_tokens.surface_0, ds.tokens.current.surface_0);
    try fixture.click(settings_sheet.high_contrast_tag);
    try expectEqual(appearance.Theme.standard, fixture.store.current.theme);
    try expectEqual(theme_dvui.tokens.surface_0, ds.tokens.current.surface_0);

    try fixture.click(settings_sheet.crash_reports_tag);
    try expect(fixture.store.current.crash_reports);
}

test "General's last two sections stack under the mix: nothing is drawn on top of a bus row" {
    // A box with `gravity_y = 0.5` directly in a VERTICAL list is placed like
    // an overlay, not packed (docs/TESTING.md → "The UI dump and lint", the
    // fourth gap) — the crash-report switch first landed in the middle of the
    // list, over the `music` and `ui` sliders, and no lint rule saw it.
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try SheetFixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(4);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.reveal(settings_sheet.crash_reports_tag);
    try fixture.settle(2);
    const window = harness.window();
    const crash = (window.tags.get(settings_sheet.crash_reports_tag) orelse return error.TagNotFound).rect;
    const contrast = (window.tags.get(settings_sheet.high_contrast_tag) orelse return error.TagNotFound).rect;
    const larger = (window.tags.get(settings_sheet.ui_larger_tag) orelse return error.TagNotFound).rect;
    const bus = (window.tags.get(settings_sheet.first_bus_tag) orelse return error.TagNotFound).rect;
    // Top to bottom: the first bus, the interface size, High contrast, the
    // crash-report switch — each starting at or below where the last ended.
    try expect(larger.y >= bus.y + bus.h - 0.5);
    try expect(contrast.y >= larger.y + larger.h - 0.5);
    try expect(crash.y >= contrast.y + contrast.h - 0.5);
}

test "Accessibility and Privacy at 175 %, in both palettes: linted and photographed" {
    const fixtures = @import("input_sheet_tests.zig");
    for ([_]appearance.Theme{ .standard, .high_contrast }) |theme| {
        var harness = try harness_mod.openShared(allocator, 1100 * 7 / 4, 900 * 7 / 4);
        defer harness.deinit();
        harness.scale = 1.75;
        harness.fixed_clock = true;
        var fixture = try SheetFixture.init(&harness);
        defer fixture.deinit();
        defer {
            appearance.installTheme(harness.window(), .standard);
            appearance.forget();
        }
        fixture.store.current.theme = theme;
        try fixture.settle(24);
        fixture.preview.openSettings();
        try fixture.settle(24);
        try fixture.reveal(settings_sheet.crash_reports_tag);
        try fixture.settle(24);
        try fixtures.blessTagged(
            &harness,
            &fixture,
            if (theme == .standard) "settings_accessibility@1.75" else "settings_accessibility_hc@1.75",
            settings_sheet.sheet_tag,
            8,
            &.{"settings_sheet.zig"},
            0,
        );
    }
}

test "at 125 % on a 175 % display the window's minimum still shows every tool bar chip, the rest in ⋯" {
    // The default 1280-pixel window at 125 % on a person's display is the
    // shell's 646-logical-pixel minimum: a ~317-pixel picture, and the narrow
    // strip (368 pixels) lost its last chips — Inspect among them — without a
    // word from any lint rule (the live drive's capture, 2026-09-26).
    const ui_dump = @import("ui_dump.zig");
    const preview_mod = @import("preview_pane.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Narrow", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    // 646 logical x 2.1875 = 1413.1 physical: the smallest window the frame
    // loop lets exist at this size.
    var harness = try harness_mod.openShared(allocator, 1414, 788);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    harness.window().content_scale = appearance.factor(125);
    var scene = try ui_dump.Scene.init(allocator, &harness, session);
    defer scene.deinit();
    try harness.settle(&scene, ui_dump.Run.settle_frames);

    const bar = scene.preview.bar_rect orelse return error.NoBar;
    for ([_]preview_mod.Tool{ .play, .pause, .stop, .move, .rotate, .scale, .overflow, .inspect }) |tool| {
        const name = tool.tagName() orelse continue;
        const found = harness.window().tags.get(name) orelse {
            std.debug.print("  the {s} chip is not drawn\n", .{name});
            return error.ChipMissing;
        };
        try expect(found.visible);
        // Inside the bar, whole: a chip past the row's edge is clipped away.
        try expect(found.rect.x >= bar.x - 0.5 and found.rect.x + found.rect.w <= bar.x + bar.w + 0.5);
    }
    try expect(scene.preview.bar_compact);
}

test "the tool bar's compact rung comes after the narrow one, and nothing comes back as it narrows" {
    const preview_mod = @import("preview_pane.zig");
    const room = struct {
        fn at(width: f32) preview_mod.BarRoom {
            return .{ .room = width, .title = 60, .pill = 0, .chips_wide = 600, .chips_narrow = 368, .chips_compact = 267, .gap = 4 };
        }
    };
    try expect(!preview_mod.planBar(room.at(700)).narrow);
    // The narrow strip with the scene switcher whole: 60 + 368 and two gaps
    // (the switcher keeps its name until the compact strip is in).
    const narrow = preview_mod.planBar(room.at(440));
    try expect(narrow.narrow and !narrow.compact);
    const compact = preview_mod.planBar(room.at(301));
    try expect(compact.narrow and compact.compact);
    // Monotone: once compact, every narrower width stays compact.
    var width: f32 = 700;
    var was_compact = false;
    while (width > 250) : (width -= 1) {
        const plan = preview_mod.planBar(room.at(width));
        if (was_compact) try expect(plan.compact);
        was_compact = plan.compact;
    }
    // A caller that names no compact strip never gets one.
    var without = room.at(301);
    without.chips_compact = 0;
    try expect(!preview_mod.planBar(without).compact);
}

test "Privacy's update rows lint clean in the Settings sheet at 1280x720, 1.0 and 1.75, and are photographed for review" {
    const update_notice = @import("update_notice.zig");
    const headless = @import("../gpu/headless.zig");
    const ui_dump = @import("ui_dump.zig");
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(720 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try SheetFixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        try fixture.settle(24);
        // Check for updates is the rows' last line: every row above it is in view.
        try fixture.reveal(update_notice.check_now_tag);
        // The wheel left the pointer over a row: off the sheet, so every row
        // is drawn at rest.
        try harness.open();
        try harness.moveTo(4, @as(f32, @floatFromInt(harness.height)) / 2);
        fixture.draw();
        try harness.close();
        try fixture.settle(24);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            const mine = std.mem.endsWith(u8, finding.src_file, "settings_sheet.zig") or std.mem.endsWith(u8, finding.src_file, "update_notice.zig");
            if (!mine) continue;
            std.debug.print("privacy @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
        // For a person reviewing the look (not a golden): the lint is the
        // measurement, this is what it measured.
        const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
        defer allocator.free(pixels);
        var path_buffer: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/settings-privacy@{d}.png", .{scale});
        try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
    }
}
