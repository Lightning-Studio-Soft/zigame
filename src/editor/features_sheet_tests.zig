//! **The sheet "What zigame can do" as a person uses it**, over the real window:
//! every area and every row, the search, one row open at a time, its four buttons,
//! and that it comes back where it was after the tour. Its layout is linted at 1.0
//! and 1.75 in a 1280 x 720 window and in the smallest one.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes it as pictures.
const std = @import("std");
const dvui = @import("dvui");
const features = @import("../project/features.zig");
const features_sheet = @import("features_sheet.zig");
const feature_door = @import("feature_door.zig");
const ui_lint = @import("ui_lint.zig");
const tour = @import("tour.zig");
const tour_steps = @import("tour_steps.zig");
const title_bar = @import("title_bar.zig");
const chat_pane = @import("chat_pane.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const Editor = @import("tour_pane_tests.zig").Editor;
const Footprint = @import("tour_pane_tests.zig").Footprint;
const wantsPictures = @import("tour_pane_tests.zig").wantsPictures;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The window with the sheet up.
fn openSheet(width: f32, height: f32, scale: f32) !*Editor {
    const editor = try Editor.create("sandbox3d", width, height, scale);
    errdefer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    editor.scene.preview.openSheet(.features);
    try editor.frames(6);
    return editor;
}

/// The lint's findings in the sheet's own files, and the words cut in it.
fn lintSheet(editor: *Editor, what: []const u8) !usize {
    var dump = try editor.measured(.shell);
    defer dump.deinit();
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    var count: usize = 0;
    for (findings.items) |finding| {
        const own = for (features_sheet.source_files) |file| {
            if (std.mem.endsWith(u8, finding.src_file, file)) break true;
        } else false;
        if (!own) continue;
        count += 1;
        std.debug.print("{s}: {s}:{d} {s}: {s}\n", .{ what, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    const area = editor.physical(features_sheet.sheet_tag) orelse return error.SheetNotOnScreen;
    for (dump.frame.widgets) |*widget| {
        const at = widget.physical;
        if (!widget.visible or at.x < area.x or at.y < area.y or at.x >= area.x + area.w or at.y >= area.y + area.h) continue;
        const cut = ui_lint.wordsCut(dump.frame.widgets, widget);
        const broken = ui_lint.wordsBroken(widget);
        if (cut == 0 and !broken) continue;
        count += 1;
        std.debug.print("{s}: \"{s}\" is {s} ({d:.1} px)\n", .{ what, widget.text, if (broken) "broken inside a word" else "cut", if (broken) widget.content.w else cut });
    }
    return count;
}

/// What is wrong with the sheet when `feature`'s row is open: the lint's
/// findings, words that are cut, and a button without its room.
fn wrongAt(editor: *Editor, feature: *const features.Feature) !usize {
    editor.scene.preview.features_sheet.reach(feature);
    try editor.frames(4);
    var wrong = try lintSheet(editor, feature.key);
    // An area's name that is too long pushes the first two out of the header.
    wrong += pushedOut(editor, feature.key, &.{ features_sheet.around_tag, features_sheet.close_tag, features_sheet.show_tag, features_sheet.try_tag });
    if (feature_door.sheetOf(feature.opens) != null) wrong += pushedOut(editor, feature.key, &.{features_sheet.open_tag});
    return wrong;
}

test "features_sheet: every feature's row lints clean open, with every button whole, in the smallest window" {
    const editor = try openSheet(642, 360, 1);
    defer editor.destroy();
    editor.one_pass = true;
    var found: usize = 0;
    for (features.all) |*feature| found += try wrongAt(editor, feature);
    try expectEqual(@as(usize, 0), found);
}

test "features_sheet: every page with a row open lints clean, at 1.0 and 1.75, in a large window and the smallest" {
    var found: usize = 0;
    for ([_][2]f32{ .{ 1280, 720 }, .{ 642, 360 } }) |size| {
        for ([_]f32{ 1, 1.75 }) |scale| {
            const editor = try openSheet(size[0], size[1], scale);
            defer editor.destroy();
            editor.one_pass = true;
            const sheet = &editor.scene.preview.features_sheet;
            for (std.enums.values(features.Area)) |area| {
                found += try wrongAt(editor, firstOf(area));
                var file: [64]u8 = undefined;
                try editor.picture(try std.fmt.bufPrint(&file, "features-{s}", .{@tagName(area)}));
            }
            found += try wrongAt(editor, features.find("tripo").?);
            try editor.picture("features-open");
            sheet.search("music");
            try editor.frames(4);
            found += try lintSheet(editor, "search");
            try editor.picture("features-search");
        }
    }
    try expectEqual(@as(usize, 0), found);
}

/// How many of these buttons are not whole: one that finds no room in its row is
/// not drawn at all, so no finding of the lint is about it. One that only has to
/// be scrolled to is whole.
fn pushedOut(editor: *Editor, what: []const u8, names: []const []const u8) usize {
    const least = 24 * editor.harness.naturalScale();
    var count: usize = 0;
    for (names) |name| {
        const button: dvui.Rect.Physical = if (editor.harness.window().tags.get(name)) |place| place.rect else .{};
        // None of them is narrower than it is tall, unless its row squeezed it.
        if (button.h >= least and button.w >= button.h - 0.5) continue;
        count += 1;
        std.debug.print("{d} x {d}, {s}: \"{s}\" is {d:.0} x {d:.0}\n", .{ editor.harness.width, editor.harness.height, what, name, button.w, button.h });
    }
    return count;
}

fn firstOf(area: features.Area) *const features.Feature {
    for (features.all) |*feature| {
        if (feature.area == area) return feature;
    }
    unreachable;
}

test "features_sheet: a press opens a row and closes the one that was open, and the same press closes it" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.features_sheet;
    try editor.click("features.page.look");
    try expectEqual(features.Area.look, sheet.page.area);
    try expectEqual(@as(?[]const u8, null), sheet.opened);
    try expect(editor.physical(features_sheet.show_tag) == null);
    try editor.click(features_sheet.first_row_tag);
    try expectEqualStrings("blender", sheet.opened orelse "nothing");
    try editor.frames(3);
    try expect(editor.physical(features_sheet.show_tag) != null);
    try editor.click(features_sheet.first_row_tag);
    try expectEqual(@as(?[]const u8, null), sheet.opened);
    // Another page starts with nothing open.
    try editor.click(features_sheet.first_row_tag);
    try editor.click("features.page.play");
    try expectEqual(@as(?[]const u8, null), sheet.opened);
}

fn lastOf(area: features.Area) *const features.Feature {
    var last: ?*const features.Feature = null;
    for (features.all) |*feature| {
        if (feature.area == area) last = feature;
    }
    return last.?;
}

/// Whether a widget's words are `name`, on however many lines: a narrow column
/// makes its lines itself (`theme_dvui.words`).
fn isNamed(shown: []const u8, name: []const u8) bool {
    if (shown.len != name.len) return false;
    for (shown, name) |letter, wanted| {
        if (letter != wanted and !(letter == '\n' and wanted == ' ')) return false;
    }
    return true;
}

/// What is wrong with the place of `feature`'s open row: its name is out of the
/// list, or its buttons are and the list has room for both.
fn wrongPlace(editor: *Editor, feature: *const features.Feature) !usize {
    const list = editor.physical(features_sheet.list_tag) orelse return error.SheetNotOnScreen;
    const scale = editor.harness.naturalScale();
    var dump = try editor.measured(.shell);
    defer dump.deinit();
    const top = for (dump.frame.widgets) |*widget| {
        const at = widget.physical;
        if (isNamed(widget.text, feature.name) and at.x > list.x and at.x < list.x + list.w and at.h > 0) break at.y - list.y;
    } else return error.RowNotDrawn;
    var foot: f32 = 0;
    for ([_][]const u8{ features_sheet.show_tag, features_sheet.try_tag, features_sheet.open_tag }) |name| {
        if (editor.harness.window().tags.get(name)) |button| foot = @max(foot, button.rect.y + button.rect.h - list.y);
    }
    const padding = 12 * scale;
    const fits = foot - top + 2 * padding <= list.h;
    // One too tall for the list shows from its top.
    if (top >= 0 and (if (fits) foot <= list.h else top <= padding)) return 0;
    std.debug.print("{d} x {d}, {s}: its name is at {d:.0} and its buttons end at {d:.0} of the list's {d:.0} px\n", .{ editor.harness.width, editor.harness.height, feature.key, top, foot, list.h });
    return 1;
}

test "features_sheet: a row that opens comes into view with its buttons, the last of a page too" {
    var wrong: usize = 0;
    for ([_][2]f32{ .{ 1280, 720 }, .{ 642, 360 } }) |size| {
        const editor = try openSheet(size[0], size[1], 1);
        defer editor.destroy();
        const sheet = &editor.scene.preview.features_sheet;
        for (std.enums.values(features.Area)) |area| {
            sheet.page = .{ .area = area };
            sheet.opened = null;
            try editor.frames(3);
            // Read to the end of the page, then press what is there.
            sheet.scroll.scrollToFraction(.vertical, 1);
            try editor.frames(2);
            const list = editor.physical(features_sheet.list_tag) orelse return error.SheetNotOnScreen;
            const end = @min(list.h, sheet.scroll.virtual_size.h * editor.harness.naturalScale());
            try editor.clickAt(.{ .x = list.x + list.w / 2, .y = list.y + end - 28 });
            const last = lastOf(area);
            try expectEqualStrings(last.key, sheet.opened orelse "none");
            try editor.frames(16);
            wrong += try wrongPlace(editor, last);
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "features_sheet: Show me shows the feature where it is, and brings the sheet back as it was" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    preview.features_sheet.reach(features.find("tripo").?);
    try editor.frames(4);
    try editor.click(features_sheet.show_tag);
    try editor.settleStep();
    try expectEqualStrings("tripo", editor.scene.tour.step().?.feature);
    try expect(preview.settings_sheet.open);
    try editor.key(.enter);
    try editor.frames(3);
    try expect(!editor.scene.tour.isOpen());
    try expect(preview.features_sheet.open and !preview.settings_sheet.open);
    try expectEqual(features.Area.look, preview.features_sheet.page.area);
    try expectEqualStrings("tripo", preview.features_sheet.opened orelse "nothing");
}

test "features_sheet: Show me around starts with something of the page, and zigame itself has the first tour" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    try editor.click("features.page.share");
    try editor.click(features_sheet.around_tag);
    try editor.settleStep();
    try expectEqualStrings("A game people can download", editor.scene.tour.step().?.title);
    try expectEqual(tour_steps.countOf(.share), editor.scene.tour.count());
    try editor.key(.escape);
    try editor.frames(3);
    try editor.click("features.page.zigame");
    try editor.click(features_sheet.around_tag);
    try editor.settleStep();
    try expectEqualStrings(tour_steps.basics()[0].title, editor.scene.tour.step().?.title);
}

test "features_sheet: Try it puts the sentence in the chat box and closes the sheet; nothing is sent, written or started" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const before = try Footprint.of(editor);
    const feature = features.find("levels").?;
    editor.scene.preview.features_sheet.reach(feature);
    try editor.frames(4);
    try editor.click(features_sheet.try_tag);
    try editor.frames(3);
    try expect(!editor.scene.preview.sheetOpen());
    try expectEqualStrings(feature.ask, std.mem.trimEnd(u8, std.mem.sliceTo(&editor.scene.chat.composer_buffer, 0), " "));
    try expectEqual(before, try Footprint.of(editor));
}

test "features_sheet: Open goes to the feature's own sheet, and Connect to Tripo's field while it is not connected" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    preview.features_sheet.reach(features.find("sounds").?);
    try editor.frames(4);
    try editor.click(features_sheet.open_tag);
    try editor.frames(3);
    try expect(preview.sound_sheet.open and !preview.features_sheet.open);

    preview.openSheet(.features);
    preview.features_sheet.reach(features.find("tripo").?);
    try editor.frames(4);
    try editor.click(features_sheet.open_tag);
    try editor.frames(4);
    try expect(preview.settings_sheet.open and preview.settings_sheet.tripo_page.linking);
    try expect(editor.scene.ctx.text_input_active);
}

test "features_sheet: /features opens it, with words it searches, and Esc leaves the search before it closes the sheet" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.features_sheet;
    try editor.frames(ui_dump.Run.settle_frames);
    try editor.click(chat_pane.composer_tag);
    try editor.typeText("/features split screen");
    try editor.key(.enter);
    try editor.frames(4);
    try expect(sheet.open);
    try expectEqualStrings("split screen", sheet.text());
    try editor.click(features_sheet.first_row_tag);
    try expectEqualStrings("same_screen", sheet.opened orelse "nothing");
    try editor.key(.escape);
    try expect(sheet.open);
    try expectEqualStrings("", sheet.text());
    try editor.key(.escape);
    try editor.frames(3);
    try expect(!sheet.open);
}

test "features_sheet: by the keyboard: the arrows turn the pages, Tab reaches a row and Enter opens it" {
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.features_sheet;
    try editor.click("features.page.look");
    try editor.key(.down);
    try expectEqual(features.Area.play, sheet.page.area);
    try editor.key(.up);
    try editor.key(.up);
    try expectEqual(features.Area.make, sheet.page.area);
    // From the list on, Tab goes over the header's buttons to the first row.
    for (0..20) |_| {
        if (sheet.opened != null) break;
        try editor.key(.tab);
        const at = dvuiFocus(editor);
        const row = editor.harness.window().tags.get(features_sheet.first_row_tag) orelse continue;
        if (at != null and at.? == row.id) try editor.key(.enter);
    }
    try expectEqualStrings("describe", sheet.opened orelse "nothing");
}

fn dvuiFocus(editor: *Editor) ?dvui.Id {
    return editor.harness.window().subwindows.focused().?.focused_widget_id;
}

/// The widgets of the list, the ones to scroll to as well.
const Listed = struct {
    dump: ui_dump.Dump,
    list: usize,

    fn of(editor: *Editor) !Listed {
        var dump = try editor.measured(.shell);
        errdefer dump.deinit();
        for (dump.frame.widgets, 0..) |*widget, index| {
            if (std.mem.eql(u8, widget.tag, features_sheet.list_tag)) return .{ .dump = dump, .list = index };
        }
        return error.SheetNotOnScreen;
    }

    /// How many of them say `words`.
    fn count(self: *const Listed, words: []const u8) usize {
        const widgets = self.dump.frame.widgets;
        var found: usize = 0;
        for (widgets) |*widget| {
            if (!isNamed(widget.text, words)) continue;
            var parent = widget.parent;
            while (parent) |up| : (parent = widgets[up].parent) {
                if (up != self.list) continue;
                found += 1;
                break;
            }
        }
        return found;
    }
};

test "features_sheet: what is new has a page of its own with all of it, and a mark in its area" {
    const version = features_sheet.newest() orelse return;
    try expect(!std.mem.eql(u8, version, "1.0"));
    const editor = try openSheet(1280, 720, 1);
    defer editor.destroy();
    const sheet = &editor.scene.preview.features_sheet;
    try editor.click("features.page.new");
    try expect(sheet.page == .new);
    try editor.picture("features-new");
    {
        var listed: Listed = try .of(editor);
        defer listed.dump.deinit();
        for (features.all) |*feature| {
            errdefer std.debug.print("{s}\n", .{feature.key});
            try expectEqual(features_sheet.isNew(feature), listed.count(feature.name) > 0);
        }
        // The page says it, so its rows don't.
        try expectEqual(0, listed.count("New"));
    }
    for (std.enums.values(features.Area)) |area| {
        errdefer std.debug.print("{s}\n", .{@tagName(area)});
        sheet.page = .{ .area = area };
        sheet.opened = null;
        try editor.frames(3);
        var fresh: usize = 0;
        for (features.all) |*feature| {
            if (feature.area == area and features_sheet.isNew(feature)) fresh += 1;
        }
        var listed: Listed = try .of(editor);
        defer listed.dump.deinit();
        try expectEqual(fresh, listed.count("New"));
    }
}

test "features_sheet: the list is searched when the words change, not on every frame" {
    var sheet: features_sheet.FeaturesSheet = .{};
    try expectEqual(@as(usize, 0), sheet.results().len);
    sheet.search("tripo");
    try expectEqualStrings("tripo", sheet.results()[0].key);
    // Emptied by hand it stays empty: the same words are not looked up again.
    sheet.found.count = 0;
    try expectEqual(@as(usize, 0), sheet.results().len);
    sheet.search("trip");
    try expectEqualStrings("tripo", sheet.results()[0].key);
}

test "features_sheet: a closed row says one sentence" {
    try expectEqualStrings("Say what you want.", features_sheet.firstSentence("Say what you want. Then wait."));
    try expectEqualStrings("Up to 8.5 km.", features_sheet.firstSentence("Up to 8.5 km. More later."));
    try expectEqualStrings("No end", features_sheet.firstSentence("No end"));
    for (features.all) |*feature| {
        const sentence = features_sheet.firstSentence(feature.what);
        if (sentence.len <= 190) continue;
        std.debug.print("the first sentence of \"{s}\" is {d} characters\n", .{ feature.key, sentence.len });
        return error.TooLong;
    }
}

test "features_sheet: looks like its recorded picture" {
    // The game of a run for pictures shows through the sheet's glass.
    if (wantsPictures()) return error.SkipZigTest;
    // The sheet is as tall as the room under the title bar, which is taller on a
    // Mac: the window is too, so that one picture stands for every system.
    const room = 684;
    const editor = try openSheet(1280, room + title_bar.height, 1.75);
    defer editor.destroy();
    editor.harness.drawn = true;
    editor.scene.preview.features_sheet.reach(features.find("tripo").?);
    try editor.frames(ui_dump.Run.settle_frames);
    const full = try editor.harness.readback(allocator);
    defer allocator.free(full);
    const sheet = editor.physical(features_sheet.sheet_tag) orelse return error.SheetNotOnScreen;
    var image = try ui_dump.crop(allocator, full, editor.harness.width, editor.harness.height, .{ .x = sheet.x, .y = sheet.y, .w = sheet.w, .h = sheet.h });
    defer image.deinit(allocator);
    try reference_picture.expect(.ui, "features_sheet@1.75", image.picture());
}
