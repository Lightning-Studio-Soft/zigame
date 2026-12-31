//! **No sheet is taller than what is in it** (docs/EDITOR.md → "Sheets"): one
//! with three rows is three rows tall, not a page with a hole in its middle.
//! The picture is measured: the tallest band of the sheet in which nothing is
//! drawn. And one with more in it than the window has room for scrolls its
//! list and keeps its buttons. Its title, its words, its buttons and its
//! fields all start on one line.
//!
//! The assets, input, settings, theme, publish and shortcuts sheets are not
//! here: their size stays put while a person filters or changes the page. The
//! merge sheet, which needs a copy of the game to merge, is measured in
//! `merge_sheet_tests.zig`.
const std = @import("std");
const dvui = @import("dvui");
const theme_dvui = @import("theme_dvui.zig");
const fixture = @import("sheet_blur_tests.zig");
const preview_sheets = @import("preview_sheets.zig");
const prefabs_sheet = @import("prefabs_sheet.zig");
const scenes_sheet = @import("scenes_sheet.zig");
const camera_sheet = @import("camera_sheet.zig");
const sound_sheet = @import("sound_sheet.zig");
const style_sheet = @import("style_sheet.zig");
const screens_sheet = @import("screens_sheet.zig");
const state_graph_sheet = @import("state_graph_sheet.zig");
const upgrade_card = @import("upgrade_card.zig");
const preview_pane = @import("preview_pane.zig");
const layout = @import("layout.zig");

const allocator = std.testing.allocator;
const Editor = fixture.Editor;
const Sheet = preview_sheets.Sheet;

/// A sheet as tall as what is in it, by the tag of its panel and, when it has
/// them, of its list and of the button under it.
const Fitted = struct {
    sheet: Sheet,
    tag: []const u8,
    list: ?[]const u8 = null,
    button: ?[]const u8 = null,
    /// The sound designer's other side.
    music: bool = false,

    fn name(self: Fitted) []const u8 {
        return if (self.music) "music" else @tagName(self.sheet);
    }

    fn open(self: Fitted, editor: *Editor) void {
        fixture.openSheet(&editor.scene.preview, self.sheet);
        editor.scene.preview.sound_sheet.mode = if (self.music) .music else .sound;
    }
};

const fitted = [_]Fitted{
    .{ .sheet = .snapshots, .tag = preview_pane.snapshot_sheet_tag },
    .{ .sheet = .style, .tag = style_sheet.sheet_tag },
    .{ .sheet = .camera, .tag = camera_sheet.sheet_tag, .list = camera_sheet.list_tag, .button = camera_sheet.save_tag },
    .{ .sheet = .prefabs, .tag = prefabs_sheet.sheet_tag, .list = prefabs_sheet.list_tag, .button = prefabs_sheet.make_tag },
    .{ .sheet = .sound, .tag = sound_sheet.sheet_tag, .list = sound_sheet.list_tag, .button = sound_sheet.save_tag },
    .{ .sheet = .sound, .tag = sound_sheet.sheet_tag, .list = sound_sheet.list_tag, .button = sound_sheet.save_tag, .music = true },
    .{ .sheet = .@"state-graph", .tag = state_graph_sheet.sheet_tag },
    .{ .sheet = .screens, .tag = screens_sheet.sheet_tag },
    .{ .sheet = .scenes, .tag = scenes_sheet.sheet_tag, .list = scenes_sheet.list_tag, .button = scenes_sheet.new_tag },
    .{ .sheet = .upgrade, .tag = upgrade_card.card_tag },
};

/// The tallest band with nothing in it that a sheet may have, in logical
/// pixels: the padding of a row and the gap to the next one.
const most_empty: f32 = 40;

/// Frames a sheet needs to come in and to know its own height.
const settled = 24;

/// What a picture of a sheet says of its layout, in physical pixels.
const Drawn = struct {
    /// The tallest band in which every pixel is the panel's own colour.
    band: u32,
    /// How far from the panel's left edge its title starts, and the first of
    /// everything on it.
    title: f32,
    left: f32,
};

fn measure(editor: *Editor, area: dvui.Rect.Physical) !Drawn {
    const harness = &editor.harness;
    const image = try harness.readback(allocator);
    defer allocator.free(image);
    const inset = 8 * harness.scale;
    const left: usize = @intFromFloat(area.x + inset);
    const right: usize = @intFromFloat(area.x + area.w - inset);
    const top: usize = @intFromFloat(area.y + inset);
    const bottom: usize = @intFromFloat(area.y + area.h - inset);
    var drawn: Drawn = .{ .band = 0, .title = area.w, .left = area.w };
    var band: u32 = 0;
    var lines: u32 = 0;
    for (top..bottom) |row| {
        const plain = image[(row * harness.width + left) * 4 ..][0..3].*;
        const first: ?usize = for (left..right) |column| {
            const here = image[(row * harness.width + column) * 4 ..][0..3].*;
            for (here, plain) |one, other| {
                if (@abs(@as(i32, one) - @as(i32, other)) > 3) break;
            } else continue;
            break column;
        } else null;
        if (first) |column| {
            if (band > 0) lines += 1;
            const start = @as(f32, @floatFromInt(column)) - area.x;
            drawn.left = @min(drawn.left, start);
            if (lines == 1) drawn.title = @min(drawn.title, start);
        }
        band = if (first == null) band + 1 else 0;
        drawn.band = @max(drawn.band, band);
    }
    return drawn;
}

/// The height the widget tagged `tag` asked for, in logical pixels.
fn asked(editor: *Editor, tag: []const u8) !f32 {
    const window = editor.harness.window();
    const found = window.tags.get(tag) orelse return error.NotDrawn;
    return (window.min_sizes.get(found.id) orelse return error.NotDrawn).h;
}

test "sheet_fit: a sheet is as tall as what is in it and starts on one line, in an empty project and in a finished game" {
    // A plain panel, not the blurred picture under it.
    theme_dvui.setBackdropCapture(false);
    defer theme_dvui.setBackdropCapture(null);
    var failed: usize = 0;
    for ([_][]const u8{ "empty", "platformer_game" }) |template| {
        for ([_]f32{ 1, 1.75 }) |scale| {
            const editor = try Editor.create(template, 1280, 720, scale);
            defer editor.destroy();
            try editor.frames(4);
            for (fitted) |one| {
                one.open(editor);
                try editor.framesToPicture(settled);
                try editor.save("sheets-fit/{s}-{s}@{d}.png", .{ one.name(), template, scale });
                const panel = (editor.harness.window().tags.get(one.tag) orelse return error.NoSheet).rect;
                const drawn = try measure(editor, panel);
                const band = @as(f32, @floatFromInt(drawn.band)) / scale;
                if (band > most_empty) {
                    std.debug.print("{s} in {s} at {d}: {d:.0} px of its {d:.0} are empty in one piece\n", .{ one.name(), template, scale, band, panel.h / scale });
                    failed += 1;
                }
                // A letter starts up to two pixels into its own box.
                if (drawn.left < drawn.title - 2 * scale) {
                    std.debug.print("{s} in {s} at {d}: something starts {d:.1} px from the edge, the title {d:.1}\n", .{ one.name(), template, scale, drawn.left / scale, drawn.title / scale });
                    failed += 1;
                }
                // This window has room for every row: it got the height it asked for.
                const list = one.list orelse continue;
                const hidden = try asked(editor, one.tag) + try asked(editor, list) - layout.list_viewport - panel.h / scale;
                if (hidden > 1) {
                    std.debug.print("{s} in {s} at {d}: {d:.0} px of its list are out of sight\n", .{ one.name(), template, scale, hidden });
                    failed += 1;
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test "sheet_fit: in a low window the list scrolls and the buttons stay in the sheet" {
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try Editor.create("platformer_game", 1000, 420, scale);
        defer editor.destroy();
        try editor.frames(4);
        for (fitted) |one| {
            const button = one.button orelse continue;
            one.open(editor);
            try editor.framesToShot(settled);
            try editor.save("sheets-fit/{s}-low@{d}.png", .{ one.name(), scale });
            const tags = &editor.harness.window().tags;
            const panel = (tags.get(one.tag) orelse return error.NoSheet).rect;
            const foot = (tags.get(button) orelse return error.NoButton).rect;
            const picture = editor.scene.preview.content_rect orelse return error.NoPicture;
            // A button pushed out has no height left, and still ends inside the sheet.
            const whole = foot.h + 1 >= layout.control_height * scale;
            if (whole and foot.y + foot.h <= panel.y + panel.h and panel.y >= picture.y and panel.y + panel.h <= picture.y + picture.h) continue;
            std.debug.print("{s} at {d}: the button is {d:.0} tall and ends at {d:.0}, the sheet at {d:.0}, the picture at {d:.0}\n", .{ one.name(), scale, foot.h, foot.y + foot.h, panel.y + panel.h, picture.y + picture.h });
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

test {
    _ = @import("sheet_fit_frames_tests.zig");
}
