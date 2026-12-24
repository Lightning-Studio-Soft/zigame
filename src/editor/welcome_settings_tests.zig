//! **Settings on the welcome screen**: the gear and `Ctrl+,` open it, it has
//! the pages that need no project, a change is saved at once, and what it
//! covers is blurred. Drawn in the editor's two passes (`sheet_blur_tests.zig`).
const std = @import("std");
const dvui = @import("dvui");
const theme_dvui = @import("theme_dvui.zig");
const title_bar = @import("title_bar.zig");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const features_sheet = @import("features_sheet.zig");
const welcome = @import("welcome.zig");
const shortcuts = @import("shortcuts.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const blur = @import("sheet_blur_tests.zig");
const harness_mod = @import("pane_test_harness.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const primary: dvui.enums.Mod = if (shortcuts.primary_is_command) .lcommand else .lcontrol;

const Screen = struct {
    harness: harness_mod.Harness,
    scene: ui_dump.WelcomeScene,

    fn init(width: f32, height: f32, scale: f32) !Screen {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
        harness.scale = scale;
        harness.fixed_clock = true;
        var scene = ui_dump.WelcomeScene.init(allocator);
        scene.sheet.title_bar = true;
        return .{ .harness = harness, .scene = scene };
    }

    fn deinit(self: *Screen) void {
        self.scene.deinit();
        self.harness.deinit();
    }

    fn finish(self: *Screen) !void {
        self.scene.ctx.settle_pass = true;
        self.scene.draw();
        try self.harness.closeSettle();
        self.scene.ctx.settle_pass = false;
        try self.harness.open();
        self.scene.draw();
        try self.harness.close();
    }

    fn frames(self: *Screen, count: usize) !void {
        for (0..count) |_| {
            try self.harness.openSettle();
            try self.finish();
        }
    }

    /// `count` frames of which only the last two are drawn: a picture of what has
    /// come to rest.
    fn framesToPicture(self: *Screen, count: usize) !void {
        try self.frames(count - 2);
        self.harness.drawn = true;
        defer self.harness.drawn = false;
        try self.frames(2);
    }

    fn press(self: *Screen, key: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.harness.openSettle();
        try self.harness.pressKeyMod(key, mod);
        try self.finish();
        try self.frames(20);
    }

    fn click(self: *Screen, name: []const u8) !void {
        const target = self.harness.window().tags.get(name) orelse return error.TagNotFound;
        const at = target.rect.center();
        try self.harness.openSettle();
        try self.harness.moveTo(at.x, at.y);
        try self.harness.press();
        try self.harness.release();
        try self.finish();
        try self.frames(20);
    }

    fn sheet(self: *Screen) *settings_sheet.SettingsSheet {
        return &self.scene.sheet.settings.sheet;
    }

    /// The band between the title bar and the sheet, where the screen's own
    /// header shows.
    fn above(self: *Screen, scale: f32) dvui.Rect.Physical {
        const width: f32 = @floatFromInt(self.harness.width);
        return .{ .x = 60 * scale, .y = 50 * scale, .w = width - 120 * scale, .h = 100 * scale };
    }
};

test "welcome_settings: the gear and Ctrl+, open Settings over the first screen and close it; Esc closes it and leaves the page under it" {
    var screen = try Screen.init(1000, 900, 1);
    defer screen.deinit();
    try screen.frames(4);
    screen.scene.sheet.goTo(.examples);
    try screen.click(title_bar.settings_tag);
    try expect(screen.sheet().open);
    try screen.press(.escape, .none);
    try expect(!screen.sheet().open);
    try expectEqual(.examples, screen.scene.sheet.page);
    try screen.press(.comma, primary);
    try expect(screen.sheet().open);
    // Opened from the keyboard, it takes a name to find at once.
    try screen.press(.comma, primary);
    try expect(!screen.sheet().open);
    // The keyboard is the first screen's again.
    try screen.press(.escape, .none);
    try expectEqual(.home, screen.scene.sheet.page);
}

test "welcome_settings: What zigame can do opens over the first screen, to read, and Settings takes its place" {
    var screen = try Screen.init(1000, 900, 1);
    defer screen.deinit();
    try screen.frames(4);
    try screen.click(welcome.tags.features);
    const list = &screen.scene.sheet.settings.features;
    try expect(list.open);
    // A row opens and says how it is done; its buttons need a project.
    try screen.click(features_sheet.first_row_tag);
    try expect(list.opened != null);
    for ([_][]const u8{ features_sheet.show_tag, features_sheet.try_tag, features_sheet.open_tag, features_sheet.around_tag }) |name| {
        try expect(screen.harness.window().tags.get(name) == null);
    }
    try screen.click(title_bar.settings_tag);
    try expect(screen.sheet().open and !list.open);
    try screen.press(.escape, .none);
    try screen.click(welcome.tags.features);
    try screen.press(.escape, .none);
    try expect(!screen.scene.sheet.settings.isOpen());
    try screen.click(welcome.tags.features);
    try screen.click(features_sheet.close_tag);
    try expect(!list.open);
}

test "welcome_settings: it has the pages that need no project, and no other" {
    var screen = try Screen.init(1000, 900, 1);
    defer screen.deinit();
    try screen.frames(4);
    screen.scene.sheet.settings.toggle(allocator);
    try screen.frames(20);
    for (std.enums.values(settings_sheet.Page)) |page| {
        const listed = screen.harness.window().tags.get(page.tag()) != null;
        try expectEqual(!page.needsProject(), listed);
        // A deep link to a project's page stays where it is.
        screen.sheet().go(page, null, allocator);
        try expect(!screen.sheet().page.needsProject());
    }
}

test "welcome_settings: a change is written to the person's file at once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], "editor.json" });
    defer allocator.free(file);
    var store = settings.Store.loadPath(allocator, file);
    defer store.deinit();
    var screen = try Screen.init(1000, 900, 1);
    defer screen.deinit();
    screen.scene.sheet.settings.store = &store;
    try screen.frames(4);
    screen.scene.sheet.settings.toggle(allocator);
    try screen.frames(20);
    try screen.click(settings_sheet.high_contrast_tag);
    try expect(store.current.theme == .high_contrast);
    var read = settings.Store.loadPath(allocator, file);
    defer read.deinit();
    try expect(read.current.theme == .high_contrast);
}

test "welcome_settings: the first screen is blurred behind it, at 1.0 and 1.75, again after its page changed" {
    theme_dvui.setBackdropCapture(true);
    defer theme_dvui.setBackdropCapture(null);
    for ([_]f32{ 1, 1.75 }) |scale| {
        var screen = try Screen.init(1000, 900, scale);
        defer screen.deinit();
        screen.harness.drawn = true;
        try screen.frames(20);
        const strip = screen.above(scale);
        const bare = try blur.detail(&screen.harness, strip);
        try expect(bare > 0.5);
        for (0..2) |_| {
            screen.scene.sheet.settings.toggle(allocator);
            try screen.frames(20);
            try blur.saveShot(&screen.harness, "sheets/welcome-settings@{d}.png", .{scale});
            try blur.expectBlurred("settings on the welcome screen", scale, bare, try blur.detail(&screen.harness, strip));
            screen.scene.sheet.goTo(.new_project);
            try screen.frames(20);
            try blur.expectBlurred("the same, over another page", scale, bare, try blur.detail(&screen.harness, strip));
            screen.scene.sheet.settings.toggle(allocator);
            screen.scene.sheet.goTo(.home);
            try screen.frames(20);
        }
    }
}

test "welcome_settings: every page it has is whole and on its pixels, at 1.0 and 1.75" {
    var wrong: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var screen = try Screen.init(1280, 720, scale);
        defer screen.deinit();
        try screen.framesToPicture(4);
        try blur.saveShot(&screen.harness, "settings/welcome@{d}.png", .{scale});
        screen.scene.sheet.settings.toggle(allocator);
        for (std.enums.values(settings_sheet.Page)) |page| {
            if (page.needsProject()) continue;
            screen.sheet().go(page, null, allocator);
            try screen.framesToPicture(20);
            try blur.saveShot(&screen.harness, "settings/welcome-{s}@{d}.png", .{ @tagName(page), scale });
            var lint = try screen.harness.lintUi(&screen.scene, allocator);
            defer lint.dump.deinit();
            defer lint.findings.deinit();
            for (lint.findings.items) |finding| {
                if (!settings_sheet.isOwnSource(finding.src_file) and !std.mem.endsWith(u8, finding.src_file, "title_bar.zig")) continue;
                std.debug.print("welcome settings {s} @{d}: {s}:{d}: {s}: {s}\n", .{ @tagName(page), scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                wrong += 1;
            }
            for (lint.dump.frame.widgets) |*widget| {
                if (!widget.visible or !settings_sheet.isOwnSource(widget.src_file)) continue;
                const cut = ui_lint.wordsCut(lint.dump.frame.widgets, widget);
                if (cut == 0) continue;
                std.debug.print("welcome settings @{d}: \"{s}\" is cut by {d:.2} px\n", .{ scale, widget.text[0..@min(widget.text.len, 60)], cut });
                wrong += 1;
            }
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}
