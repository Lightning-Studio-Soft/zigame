//! **Every page of Settings, drawn and measured** (docs/EDITOR.md →
//! "Settings"): in a usual window and a small one, at 1.0 and 1.75, nothing is
//! cut off, off its pixel or out of its column. A picture of each goes to
//! `.zig-cache/ui-review/settings/`, to look at.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const settings_sheet = @import("settings_sheet.zig");
const settings_nav = @import("settings_nav.zig");
const settings_catalog = @import("settings_catalog.zig");
const settings_rows = @import("settings_rows.zig");
const input_sheet = @import("input_sheet.zig");
const haptics = @import("../runtime/haptics.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");
const behaviour = @import("../project/behaviour.zig");
const while_playing = @import("kept_settings_group.zig").while_playing;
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

/// How much wider than its field the words in it are, an example of what to type or
/// what the project says: here none is longer than the page.
fn fieldCut(widgets: []const ui_lint.Widget, widget: *const ui_lint.Widget) f32 {
    if (!std.mem.eql(u8, widget.name, "TextLayout") or widget.text.len == 0) return 0;
    var at = widget.parent;
    const field = while (at) |index| : (at = widgets[index].parent) {
        if (std.mem.eql(u8, widgets[index].name, "TextEntry")) break &widgets[index];
    } else return 0;
    const cut = (widget.min_size orelse return 0).w - field.content.w;
    return if (cut > 1) cut else 0;
}

/// How much of a paragraph's last line its row cuts off: a row with a height of
/// its own under words that wrapped.
fn linesCut(widget: *const ui_lint.Widget) f32 {
    if (!std.mem.eql(u8, widget.name, "TextLayout")) return 0;
    const wanted = widget.min_size orelse return 0;
    const given = widget.margin orelse return 0;
    const cut = wanted.h - given.h;
    return if (cut > 1) cut else 0;
}

/// How much of its words `widget` leaves out, in logical pixels.
fn wordsLost(widgets: []const ui_lint.Widget, widget: *const ui_lint.Widget) f32 {
    return @max(ui_lint.wordsCut(widgets, widget), linesCut(widget));
}

/// The words that `widget`'s are drawn over, or null: two in one box that share
/// some of their place. `ui_lint.overlap` takes boxes that lie on each other for
/// meant.
fn wordsUnder(widgets: []const ui_lint.Widget, widget: usize) ?[]const u8 {
    const parent = widgets[widget].parent orelse return null;
    if (firstWords(widgets, widget) == null) return null;
    const mine = widgets[widget].border;
    for (widgets[parent + 1 .. widget], parent + 1..) |*other, index| {
        // The sheet itself lies over what is behind it.
        if (other.parent != parent or !isOwn(widgets, other)) continue;
        const wide = @min(mine.x + mine.w, other.border.x + other.border.w) - @max(mine.x, other.border.x);
        const high = @min(mine.y + mine.h, other.border.y + other.border.h) - @max(mine.y, other.border.y);
        if (wide > 2 and high > 2) if (firstWords(widgets, index)) |words| return words;
    }
    return null;
}

/// The first words in a widget or in what it holds: that follows it, deeper.
fn firstWords(widgets: []const ui_lint.Widget, widget: usize) ?[]const u8 {
    if (widgets[widget].text.len > 0) return widgets[widget].text;
    for (widgets[widget + 1 ..]) |*inside| {
        if (inside.depth <= widgets[widget].depth) return null;
        if (inside.text.len > 0) return inside.text;
    }
    return null;
}

/// Whether the sheet draws `widget`. The words of a button, a checkbox or a field are
/// drawn in the design system's own files, inside what the sheet drew.
fn isOwn(widgets: []const ui_lint.Widget, widget: *const ui_lint.Widget) bool {
    if (settings_sheet.isOwnSource(widget.src_file)) return true;
    var at = widget.parent;
    while (at) |index| : (at = widgets[index].parent) {
        if (settings_sheet.isOwnSource(widgets[index].src_file)) return true;
    }
    return false;
}

/// Draws the sheet's findings, and answers how many there are.
fn findings(editor: *blur.Editor, what: []const u8, scale: f32) !usize {
    editor.scene.pass = .only;
    var lint = try editor.harness.lintUi(editor.scene, allocator);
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
        if (!widget.visible or !isOwn(widgets, widget)) continue;
        const cut = @max(wordsLost(widgets, widget), fieldCut(widgets, widget));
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
            try editor.framesToPicture(20);
            try editor.save("settings/{s}{s}@{d}.png", .{ size.name, @tagName(page), scale });
            wrong += try findings(editor, @tagName(page), scale);
        }
        // Rendering with everything open, and a size and a rate of the file's
        // own, which have a button more.
        try editor.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}");
        preview.settings_sheet.go(.rendering, editor.session, allocator);
        const rendering = &preview.settings_sheet.rendering_page;
        rendering.more_open = true;
        for ([_][]const u8{ "more", "more-below", "more-end" }) |what| {
            try editor.framesToPicture(20);
            try editor.save("settings/{s}rendering-{s}@{d}.png", .{ size.name, what, scale });
            wrong += try findings(editor, what, scale);
            rendering.scroll.viewport.y = @min(rendering.scroll.viewport.y + rendering.scroll.viewport.h * 0.8, rendering.scroll.scrollMax(.vertical));
        }
        // And its last rows, the textures'.
        rendering.scroll.viewport.y = rendering.scroll.scrollMax(.vertical);
        try editor.framesToPicture(20);
        try editor.save("settings/{s}rendering-end@{d}.png", .{ size.name, scale });
        wrong += try findings(editor, "rendering's end", scale);
        // Network has more than it shows at once too: the rows about hits.
        preview.settings_sheet.go(.network, editor.session, allocator);
        const network = &preview.settings_sheet.network_page.scroll;
        try editor.framesToPicture(20);
        network.viewport.y = network.scrollMax(.vertical);
        try editor.framesToPicture(20);
        try editor.save("settings/{s}network-end@{d}.png", .{ size.name, scale });
        wrong += try findings(editor, "network's end", scale);
        // The search, with an answer from each group and with none.
        const nav = &preview.settings_sheet.nav;
        for ([_][]const u8{ "volume", "zzz" }) |typed| {
            @memset(&nav.query, 0);
            @memcpy(nav.query[0..typed.len], typed);
            try editor.framesToPicture(20);
            try editor.save("settings/{s}search-{s}@{d}.png", .{ size.name, typed, scale });
            wrong += try findings(editor, typed, scale);
        }
        // Project details of a game that was upgraded: a switch for all it
        // keeps, which is more than the page shows at once.
        try editor.session.project.setManifestKey(allocator, behaviour.key, "{\"as\":\"1.0.0\",\"strict_save_keys\":true}");
        preview.settings_sheet.go(.metadata, editor.session, allocator);
        const scroll = &preview.settings_sheet.metadata_page.scroll;
        for ([_][]const u8{ "upgraded", "upgraded-end" }) |what| {
            try editor.framesToPicture(20);
            try editor.save("settings/{s}metadata-{s}@{d}.png", .{ size.name, what, scale });
            wrong += try findings(editor, what, scale);
            scroll.viewport.y = scroll.scrollMax(.vertical);
        }
        // A press on one while the game plays: the longest words of a footer.
        try editor.session.ops().setPlayState(.playing);
        preview.settings_sheet.kept.problem = while_playing;
        try editor.framesToPicture(20);
        try editor.save("settings/{s}metadata-upgraded-playing@{d}.png", .{ size.name, scale });
        wrong += try findings(editor, "upgraded-playing", scale);
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_pages: every page is whole and on its pixels in a usual window, at 1.0 and 1.75" {
    try sweep(usual);
}

test "settings_pages: every page is whole and on its pixels in a small window, at 1.0 and 1.75" {
    try sweep(small);
}

/// Whether a row's words are broken inside: their column is too narrow for a
/// word of a dozen letters, or their lines were not made between words.
fn wordsSquashed(widget: *const ui_lint.Widget) bool {
    if (!std.mem.eql(u8, widget.name, "TextLayout") or widget.text.len == 0 or !widget.visible) return false;
    if (!settings_sheet.isOwnSource(widget.src_file)) return false;
    return widget.content.w < 80 or ui_lint.wordsBroken(widget);
}

/// How much of the page's scrolled part is on the sheet, logical pixels: what
/// its name, the words about it and its footer leave.
fn pageRoom(widgets: []const ui_lint.Widget) !f32 {
    const content = for (widgets) |*widget| {
        if (std.mem.eql(u8, widget.tag, settings_sheet.content_tag)) break widget.content;
    } else return error.NoPage;
    for (widgets) |*widget| {
        if (!std.mem.endsWith(u8, widget.tag, ".viewport")) continue;
        return @min(widget.content.y + widget.content.h, content.y + content.h) - widget.content.y;
    }
    return error.NothingScrolls;
}

test "settings_pages: a page keeps room for a setting and every word is whole, in the smallest window at 1.0 and 1.75" {
    var wrong: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("platformer_game", 642, 360, scale);
        defer editor.destroy();
        editor.harness.drawn = false;
        const preview = &editor.scene.preview;
        try editor.frames(8);
        preview.openSettings();
        // Input's cards for controllers and for two at one keyboard, too.
        var pads: haptics.RecordingDevice = .{ .names = &.{ "Xbox Series X Controller", "Pad" } };
        editor.session.setHaptics(pads.device());
        defer editor.session.setHaptics(null);
        try editor.session.ops().setInputMap(.{ .action = "", .local_players = 2 });
        // All of Rendering's rows, the ones with a button more too.
        try editor.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}");
        for (std.enums.values(Page)) |page| {
            preview.settings_sheet.go(page, editor.session, allocator);
            preview.settings_sheet.rendering_page.more_open = true;
            try editor.frames(12);
            editor.scene.pass = .only;
            var lint = try editor.harness.lintUi(editor.scene, allocator);
            defer lint.dump.deinit();
            defer lint.findings.deinit();
            wrong += wordsWrong(lint.dump.frame.widgets, page, scale);
            // A policy's name is made to fit, so its label is never cut.
            if (page == .permissions) for (lint.dump.frame.widgets) |*widget| {
                if (std.mem.eql(u8, widget.text, "safe · built in")) break;
            } else {
                std.debug.print("settings permissions @{d}: the policy safe is not named whole\n", .{scale});
                wrong += 1;
            };
            // Room for a setting's name and a line of its help. The bindings are
            // `/input`'s own list.
            if (page == .input) continue;
            const room = try pageRoom(lint.dump.frame.widgets);
            if (room >= 48) continue;
            std.debug.print("settings {s} @{d}: its settings have {d:.0} px\n", .{ @tagName(page), scale, room });
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

/// How many of a page's words are cut or drawn over others, what is scrolled out
/// of sight too; each is printed.
pub fn wordsWrong(widgets: []const ui_lint.Widget, page: Page, scale: f32) usize {
    var wrong: usize = 0;
    for (widgets, 0..) |*widget, index| {
        if (!isOwn(widgets, widget)) continue;
        if (wordsUnder(widgets, index)) |under| {
            std.debug.print("settings {s} @{d}: \"{s}\" at {s}:{d} is drawn over \"{s}\"\n", .{ @tagName(page), scale, firstWords(widgets, index).?, widget.src_file, widget.src_line, under });
            wrong += 1;
        }
        const cut = @max(wordsLost(widgets, widget), fieldCut(widgets, widget));
        if (cut == 0 and !wordsSquashed(widget)) continue;
        std.debug.print("settings {s} @{d}: \"{s}\" at {s}:{d} has a column {d:.0} px wide and is cut by {d:.2} px\n", .{ @tagName(page), scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, widget.content.w, cut });
        wrong += 1;
    }
    return wrong;
}

/// Open `page` at `setting`, or at its first with null, as the tour does, and
/// say when it shows less of it than it could. True when that setting is there:
/// some come with a controller, or once something was allowed.
fn opensAt(editor: *blur.Editor, page: Page, setting: ?settings_catalog.Setting, wrong: *usize) !bool {
    editor.scene.preview.settings_sheet.go(page, editor.session, allocator);
    settings_rows.point(setting);
    try editor.frames(8);
    const found = settings_rows.pointed() orelse return false;
    if (found.above > 1 or found.rect.h + 1 < @min(found.tall, found.room)) {
        std.debug.print("settings {s}, {s}: {d:.0} of {d:.0} px show, {d:.0} scrolled past, with room for {d:.0}\n", .{ @tagName(page), if (setting) |named| @tagName(named) else "its first", found.rect.h, found.tall, found.above, found.room });
        wrong.* += 1;
    }
    return true;
}

test "settings_pages: a page opened at a setting shows it from its first line, as much of it as there is room for, in two small windows" {
    const sizes = [_][3]f32{ .{ 1280.0 / 1.75, 720.0 / 1.75, 1.75 }, .{ 642, 360, 1 } };
    var wrong: usize = 0;
    for (sizes) |size| {
        const editor = try blur.Editor.create("platformer_game", size[0], size[1], size[2]);
        defer editor.destroy();
        editor.harness.drawn = false;
        try editor.frames(8);
        editor.scene.preview.openSettings();
        // The last of a page first: the page has not been drawn yet then, and
        // knows neither its own height nor the setting's.
        const all = std.enums.values(settings_catalog.Setting);
        var measured: usize = 0;
        for (0..all.len) |index| {
            const setting = all[all.len - 1 - index];
            if (try opensAt(editor, setting.info().page, setting, &wrong)) measured += 1;
        }
        try std.testing.expect(measured > 40);
        for (std.enums.values(Page)) |page| {
            // The bindings and the controllers are rows of `/input`'s own.
            if (page == .input or try opensAt(editor, page, null, &wrong)) continue;
            std.debug.print("settings {s}: its first setting is not on screen\n", .{@tagName(page)});
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

/// The one visible widget `file` drew whose words end in `words`, or whose tag
/// that is.
fn drawn(widgets: []const ui_lint.Widget, file: []const u8, words: []const u8) !*const ui_lint.Widget {
    for (widgets) |*widget| {
        if (!widget.visible or !std.mem.eql(u8, widget.src_file, file)) continue;
        if (std.mem.eql(u8, widget.tag, words) or std.mem.endsWith(u8, widget.text, words)) return widget;
    }
    std.debug.print("{s} drew no \"{s}\"\n", .{ file, words });
    return error.NotDrawn;
}

/// The filled box around `widget`, or itself when it is one.
fn filled(widgets: []const ui_lint.Widget, widget: *const ui_lint.Widget) *const ui_lint.Widget {
    var at = widget;
    while (!at.background) at = &widgets[at.parent orelse return at];
    return at;
}

/// What `box` holds first.
fn first(widgets: []const ui_lint.Widget, box: *const ui_lint.Widget) *const ui_lint.Widget {
    for (widgets) |*widget| {
        if (&widgets[widget.parent orelse continue] == box) return widget;
    }
    return box;
}

test "settings_pages: the Input page's words start and its boxes end where every page's do" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("platformer_game", usual.width, usual.height, scale);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        try editor.frames(8);
        preview.openSettings();
        preview.settings_sheet.go(.input, editor.session, allocator);
        try editor.frames(20);
        editor.scene.pass = .only;
        var lint = try editor.harness.lintUi(editor.scene, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        const widgets = lint.dump.frame.widgets;

        const title = try drawn(widgets, "settings_sheet.zig", Page.input.title());
        const count = try drawn(widgets, "input_sheet.zig", " actions");
        try std.testing.expectApproxEqAbs(title.content.x, count.content.x, 0.6);

        const page = try drawn(widgets, "settings_sheet.zig", settings_sheet.content_tag);
        // `settings_rows.gutter`, which only a frame can ask for.
        const gutter = @round(ds.tokens.current.space_md * scale) / scale;
        const edge = page.border.x + page.border.w - gutter;
        const boxes = [_]*const ui_lint.Widget{
            try drawn(widgets, "input_sheet.zig", input_sheet.reset_tag),
            first(widgets, try drawn(widgets, "input_sheet.zig", input_sheet.filter_tag)),
            filled(widgets, try drawn(widgets, "input_sheet.zig", "Horizontal")),
        };
        for (boxes) |box| {
            errdefer std.debug.print("@{d}: {s} at {s}:{d}\n", .{ scale, box.label(), box.src_file, box.src_line });
            try std.testing.expectApproxEqAbs(edge, box.border.x + box.border.w, 0.6);
        }
    }
}
