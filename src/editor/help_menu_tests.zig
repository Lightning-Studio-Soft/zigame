//! The help button of the status strip, and its menu, in the real window: every
//! row does what it says, by the mouse and by the keyboard, and `F1` still opens
//! the shortcuts.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes the open menu as pictures.
const std = @import("std");
const dvui = @import("dvui");
const help_menu = @import("help_menu.zig");
const features_sheet = @import("features_sheet.zig");
const preview_pane = @import("preview_pane.zig");
const tour_steps = @import("tour_steps.zig");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;
const Footprint = @import("tour_pane_tests.zig").Footprint;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn open(width: f32, height: f32, scale: f32) !*Editor {
    const editor = try Editor.create("sandbox3d", width, height, scale);
    errdefer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    try editor.click(help_menu.button_tag);
    try editor.frames(3);
    try expect(editor.physical(help_menu.menu_tag) != null);
    return editor;
}

test "help_menu: each row does what it says, and closes the menu" {
    const editor = try open(1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    const before = try Footprint.of(editor);

    try editor.click(help_menu.Item.features.tag());
    try expect(preview.features_sheet.open and !preview.show_help_menu);

    try editor.click(help_menu.button_tag);
    try editor.click(help_menu.Item.shortcuts.tag());
    try expect(preview.show_shortcuts and !preview.features_sheet.open);

    try editor.click(help_menu.button_tag);
    try editor.click(help_menu.Item.tour.tag());
    try editor.settleStep();
    try expectEqualStrings(tour_steps.basics()[0].title, editor.scene.tour.step().?.title);
    try editor.key(.escape);

    // The last two are pages. A test opens no browser: the pane keeps the address.
    try editor.click(help_menu.button_tag);
    try expectEqual(@as(?[]const u8, null), preview.opened_page);
    try editor.click(help_menu.Item.docs.tag());
    try expectEqualStrings(help_menu.Item.docs.page().?, preview.opened_page.?);
    try editor.click(help_menu.button_tag);
    try editor.click(help_menu.Item.problem.tag());
    try expect(std.mem.endsWith(u8, preview.opened_page.?, "/issues/new/choose"));
    try expect(!preview.show_help_menu);
    try expectEqual(before, try Footprint.of(editor));
}

test "help_menu: Esc, a press elsewhere and the button itself close it" {
    const editor = try open(1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.key(.escape);
    try expect(!preview.show_help_menu);
    try editor.click(help_menu.button_tag);
    try expect(preview.show_help_menu);
    try editor.click(help_menu.button_tag);
    try expect(!preview.show_help_menu);
    try editor.click(help_menu.button_tag);
    try editor.click(@import("chat_pane.zig").composer_tag);
    try expect(!preview.show_help_menu);
}

test "help_menu: by the keyboard alone: Tab goes down the rows and Enter picks one; F1 opens the shortcuts as before" {
    const editor = try open(1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    // The menu took the keyboard as it opened.
    try editor.key(.tab);
    try editor.key(.enter);
    try editor.frames(2);
    try expect(preview.features_sheet.open and !preview.show_help_menu);
    try editor.key(.f1);
    try expect(preview.show_shortcuts and !preview.features_sheet.open);
    try editor.key(.f1);
    try expect(!preview.show_shortcuts);
}

test "help_menu: it is whole in the smallest window too, and lints clean at 1.0 and 1.75" {
    var found: usize = 0;
    for ([_][2]f32{ .{ 1280, 720 }, .{ 642, 360 } }) |size| {
        for ([_]f32{ 1, 1.75 }) |scale| {
            const editor = try open(size[0], size[1], scale);
            defer editor.destroy();
            const menu = editor.physical(help_menu.menu_tag).?;
            for (std.enums.values(help_menu.Item)) |item| {
                const row = editor.physical(item.tag()) orelse return error.RowNotOnScreen;
                try expect(row.x >= menu.x and row.y >= menu.y and row.x + row.w <= menu.x + menu.w and row.y + row.h <= menu.y + menu.h);
            }
            try expect(menu.y >= 0 and menu.y + menu.h <= size[1] * scale);
            var dump = try editor.measured(.shell);
            defer dump.deinit();
            var findings = try dump.lint(allocator, .{});
            defer findings.deinit();
            for (findings.items) |finding| {
                if (!std.mem.endsWith(u8, finding.src_file, "help_menu.zig") and !std.mem.endsWith(u8, finding.src_file, "preview_status.zig")) continue;
                std.debug.print("{d} x {d} at {d}: {s}:{d} {s}: {s}\n", .{ size[0], size[1], scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                found += 1;
            }
            try editor.picture("help-menu");
        }
    }
    try expectEqual(@as(usize, 0), found);
}

test "help_menu: only the pages leave the editor" {
    for (std.enums.values(help_menu.Item)) |item| {
        const leaves = item == .docs or item == .problem;
        try expectEqual(leaves, item.page() != null);
        if (item.page()) |page| try expect(std.mem.startsWith(u8, page, "https://"));
        try expect(item.title().len <= 24);
    }
}
