//! **Every page of Settings, drawn and measured** (docs/EDITOR.md →
//! "Settings"): in a usual window and a small one, at 1.0 and 1.75, nothing is
//! cut off, off its pixel or out of its column. A picture of each goes to
//! `.zig-cache/ui-review/settings/`, to look at.
const std = @import("std");
const dvui = @import("dvui");
const settings_sheet = @import("settings_sheet.zig");
const settings_nav = @import("settings_nav.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");
const blur = @import("sheet_blur_tests.zig");

const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;
const Page = settings_sheet.Page;

/// Wheel the page tagged `tag` into the side list's view, as a small window's
/// list holds more than it shows. Nothing for any other tag.
pub fn reachPage(harness: anytype, body: anytype, tag: []const u8) !void {
    for (std.enums.values(Page)) |page| {
        if (std.mem.eql(u8, page.tag(), tag)) return harness.wheelIntoView(body, settings_nav.list_tag, tag, 0);
    }
}

const Size = struct { name: []const u8, width: f32, height: f32 };
const usual: Size = .{ .name = "", .width = 1280, .height = 720 };
const small: Size = .{ .name = "small-", .width = 900, .height = 560 };

/// How much of a paragraph's last line its row cuts off: a row with a height of
/// its own under words that wrapped.
fn linesCut(widget: *const ui_lint.Widget) f32 {
    if (!std.mem.eql(u8, widget.name, "TextLayout")) return 0;
    const wanted = widget.min_size orelse return 0;
    const given = widget.margin orelse return 0;
    const cut = wanted.h - given.h;
    return if (cut > 1) cut else 0;
}

/// Draws the sheet's findings, and answers how many there are.
fn findings(editor: *blur.Editor, what: []const u8, scale: f32) !usize {
    editor.scene.pass = .only;
    var lint = try editor.harness.lintUi(&editor.scene, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    var count: usize = 0;
    for (lint.findings.items) |finding| {
        if (!settings_sheet.isOwnSource(finding.src_file)) continue;
        std.debug.print("settings {s} @{d}: {s}:{d}: {s}: {s}\n", .{ what, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        count += 1;
    }
    const widgets = lint.dump.frame.widgets;
    for (widgets) |*widget| {
        if (!widget.visible or !settings_sheet.isOwnSource(widget.src_file)) continue;
        const cut = @max(ui_lint.wordsCut(widgets, widget), linesCut(widget));
        if (cut == 0) continue;
        std.debug.print("settings {s} @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ what, scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        count += 1;
    }
    return count;
}

fn sweep(size: Size) !void {
    var wrong: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("platformer_game", size.width, size.height, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.frames(8);
        preview.openSettings();
        for (std.enums.values(Page)) |page| {
            preview.settings_sheet.go(page, editor.session, allocator);
            try editor.frames(20);
            try editor.save("settings/{s}{s}@{d}.png", .{ size.name, @tagName(page), scale });
            wrong += try findings(editor, @tagName(page), scale);
        }
        // The search, with an answer from each group and with none.
        const nav = &preview.settings_sheet.nav;
        for ([_][]const u8{ "volume", "zzz" }) |typed| {
            @memset(&nav.query, 0);
            @memcpy(nav.query[0..typed.len], typed);
            try editor.frames(20);
            try editor.save("settings/{s}search-{s}@{d}.png", .{ size.name, typed, scale });
            wrong += try findings(editor, typed, scale);
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_pages: every page is whole and on its pixels in a usual window, at 1.0 and 1.75" {
    try sweep(usual);
}

test "settings_pages: every page is whole and on its pixels in a small window, at 1.0 and 1.75" {
    try sweep(small);
}
