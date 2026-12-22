//! **The settings button in the title bar, and its shortcut** (docs/EDITOR.md →
//! "Settings"): a gear that opens and closes the sheet, whose rect is a hole in
//! the strip the window is dragged by, and `Ctrl+,` from anywhere.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const title_bar = @import("title_bar.zig");
const shortcuts = @import("shortcuts.zig");
const settings_nav = @import("settings_nav.zig");
const input_sheet = @import("input_sheet.zig");
const blur = @import("sheet_blur_tests.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn overlaps(one: dvui.Rect, other: dvui.Rect) bool {
    return !one.intersect(other).empty();
}

test "settings_button: it is in the bar between the captions and the window's buttons, and the window is not dragged by it" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("empty", 1280, 720, scale);
        defer editor.destroy();
        title_bar.declared = .{};
        defer title_bar.declared = .{};
        try editor.frames(4);
        const declared = &title_bar.declared;
        const gear = declared.settings orelse return error.NoSettingsButton;
        try expect(gear.w >= 20 and gear.h >= 20);
        try expect(gear.x > declared.drag.x and gear.x + gear.w <= declared.drag.x + declared.drag.w);
        try expect(gear.y >= declared.drag.y and gear.y + gear.h <= declared.drag.y + declared.drag.h);
        var holes: usize = 0;
        for (declared.regions().buttons) |hole| {
            if (std.meta.eql(hole, gear)) {
                holes += 1;
            } else try expect(!overlaps(hole, gear));
        }
        try expectEqual(@as(usize, 1), holes);
        // Left of the window's own buttons where the bar draws them.
        for (declared.buttons[0..declared.button_count]) |button| try expect(gear.x + gear.w <= button.x + 0.5);
    }
}

test "settings_button: a press opens Settings and a second one closes it" {
    const editor = try blur.Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.settings_sheet;
    try editor.frames(4);
    try editor.click(title_bar.settings_tag);
    try expect(sheet.open);
    try editor.frames(20);
    // Opened by the pointer it leaves the keyboard be: no field is ringed.
    try editor.click(title_bar.settings_tag);
    try expect(!sheet.open);
}

test "settings_button: Ctrl+, opens Settings from the chat's box with the search ready, and closes it; a key being bound takes it instead" {
    const editor = try blur.Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    editor.scene.claim_window_keys = true;
    const preview = &editor.scene.preview;
    const sheet = &preview.settings_sheet;
    try editor.frames(4);
    try editor.press(.comma, shortcuts.primary_mod);
    try editor.frames(10);
    try expect(sheet.open);
    // What is typed next is searched for.
    const Typed = struct {
        pub fn send(_: @This(), harness: *@import("pane_test_harness.zig").Harness) !void {
            try harness.typeText("volume");
        }
    };
    try editor.frameWith(Typed{});
    try editor.frames(4);
    try expect(sheet.nav.searching());
    try expect(editor.harness.window().tags.get(settings_nav.result_tags[0]) != null);
    // Esc leaves the search, then the sheet.
    try editor.press(.escape, .none);
    try expect(sheet.open and !sheet.nav.searching());
    try editor.press(.comma, shortcuts.primary_mod);
    try expect(!sheet.open);

    // The Input page is listening for a key: the chord is that key.
    preview.openSettings();
    sheet.go(.input, editor.session, allocator);
    try editor.frames(20);
    try editor.click(input_sheet.first_binding_tag);
    try expect(preview.input.isListening());
    try editor.press(.comma, shortcuts.primary_mod);
    try expect(sheet.open);
}

/// Whether the last input was a key, asked inside a frame.
const Ask = struct {
    keyboard: *bool,

    pub fn send(input: @This(), _: *@import("pane_test_harness.zig").Harness) !void {
        input.keyboard.* = ds.focusVisible();
    }
};

test "settings_button: a new window starts with no key pressed, whatever the last test pressed, so its search is not ringed" {
    var keyboard = false;
    {
        const editor = try blur.Editor.create("empty", 1280, 720, 1);
        defer editor.destroy();
        try editor.frames(2);
        try editor.press(.f6, .none);
        try editor.frameWith(Ask{ .keyboard = &keyboard });
        try expect(keyboard);
    }
    const editor = try blur.Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    try editor.frameWith(Ask{ .keyboard = &keyboard });
    try expect(!keyboard);
}

test "settings_button: the arrows walk the side list, a page at a time, and open what they reach" {
    const editor = try blur.Editor.create("empty", 1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.settings_sheet;
    editor.scene.preview.openSettings();
    try editor.frames(20);
    try editor.click(sheet.page.tag());
    try expectEqual(.appearance, sheet.page);
    try editor.press(.down, .none);
    try editor.frames(2);
    try expectEqual(.agent, sheet.page);
    try editor.press(.down, .none);
    try editor.frames(2);
    try expectEqual(.permissions, sheet.page);
    try editor.press(.up, .none);
    try editor.frames(2);
    try expectEqual(.agent, sheet.page);
}
