//! **The sheets under the tour.** Whoever asks to be shown something may be in the
//! middle of something else: the sheet that was up is put away meanwhile and is
//! back as it was, with what they typed there, and a person who opens or closes one
//! themselves has taken over. "Show me around" begins at the page it was pressed on.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes the offer after a build and what it shows.
const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const features = @import("../project/features.zig");
const chat_composer = @import("chat_composer.zig");
const feature_door = @import("feature_door.zig");
const features_sheet = @import("features_sheet.zig");
const input_sheet = @import("input_sheet.zig");
const lane_views_demo = @import("lane_views_demo.zig");
const publish_sheet = @import("publish_sheet.zig");
const scenes_sheet = @import("scenes_sheet.zig");
const tip_line = @import("tip_line.zig");
const tips = @import("tips.zig");
const tour = @import("tour.zig");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn openEditor() !*Editor {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    errdefer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    return editor;
}

/// `words` into a text field, as if they had been typed there.
fn write(field: []u8, words: []const u8) void {
    @memset(field, 0);
    @memcpy(field[0..words.len], words);
}

fn written(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}

// ─── What it leaves as it was ───────────────────────────────────────────────

test "leaving in the middle closes what the tour opened and brings back the sheet that was up" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.frames(ui_dump.Run.settle_frames);

    // Nothing was up: nothing is.
    editor.walk().show(tour.Request.parse("sharing").?);
    try editor.settleStep();
    try expectEqual(@as(?feature_door.Sheet, .publish), preview.openedSheet());
    try editor.key(.escape);
    try expectEqual(@as(?feature_door.Sheet, null), preview.openedSheet());

    // The sounds were up: they come back.
    preview.openSheet(.sound);
    try editor.frames(4);
    editor.walk().show(tour.Request.parse("tripo").?);
    try editor.settleStep();
    try expectEqual(@as(?feature_door.Sheet, .settings), preview.openedSheet());
    try editor.key(.escape);
    try expectEqual(@as(?feature_door.Sheet, .sound), preview.openedSheet());
    preview.closeSheets();
    try editor.frames(4);

    // Settings was up on a page of its own: it comes back on that page.
    preview.openSettingsAt(.lanes);
    try editor.frames(4);
    editor.walk().show(tour.Request.parse("tripo").?);
    try editor.settleStep();
    try expect(preview.settings_sheet.page != .lanes);
    try editor.key(.enter);
    try expectEqual(@as(?feature_door.Sheet, .settings), preview.openedSheet());
    try expect(preview.settings_sheet.page == .lanes);
}

test "a person who opens or closes a sheet in the middle has taken over, and the tour touches nothing more" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.frames(ui_dump.Run.settle_frames);

    preview.openSheet(.sound);
    try editor.frames(4);
    editor.walk().show(tour.Request.parse("publish").?);
    try editor.settleStep();
    preview.closeSheets();
    try editor.frames(3);
    try expect(!editor.walk().isOpen());
    try expect(!preview.sheetOpen());
    try expect(editor.scene.tour_done);

    editor.walk().show(tour.Request.parse("publish").?);
    try editor.settleStep();
    preview.openSheet(.camera);
    try editor.frames(3);
    try expect(!editor.walk().isOpen());
    try expectEqual(@as(?feature_door.Sheet, .camera), preview.openedSheet());
}

test "every sheet that was up before a place was shown is up again, by Esc and by the last button" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    var lost: usize = 0;
    for (std.enums.values(feature_door.Sheet)) |sheet| for ([_]dvui.enums.Key{ .escape, .enter }) |code| {
        errdefer std.debug.print("{s}, {s}\n", .{ @tagName(sheet), @tagName(code) });
        preview.closeSheets();
        try editor.frames(2);
        preview.openSheet(sheet);
        try editor.frames(4);
        try expectEqual(@as(?feature_door.Sheet, sheet), preview.openedSheet());
        const place: feature_door.Sheet = if (sheet == .settings) .publish else .settings;
        try editor.showFeature(if (sheet == .settings) "publish" else "tripo");
        try expectEqual(@as(?feature_door.Sheet, place), preview.openedSheet());
        try editor.key(code);
        try editor.frames(4);
        try expect(!editor.walk().isOpen());
        if (preview.openedSheet() == sheet) continue;
        std.debug.print("{s}: is not up any more after {s}\n", .{ @tagName(sheet), @tagName(code) });
        lost += 1;
    };
    try expectEqual(0, lost);
}

// ─── What was typed ─────────────────────────────────────────────────────────

test "what was typed on the Theme sheet, and not applied, is there again after a place was shown over it" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    preview.openSheet(.theme);
    try editor.frames(8);
    const accent = &preview.theme_sheet.values[4];
    write(accent, "#ff8800");
    try editor.frames(4);
    try editor.showFeature("tripo");
    try editor.key(.escape);
    try editor.frames(6);
    try expectEqual(@as(?feature_door.Sheet, .theme), preview.openedSheet());
    try expectEqualStrings("#ff8800", written(accent));
    // Closed by hand it is forgotten, as always.
    preview.closeSheets();
    preview.openSheet(.theme);
    try editor.frames(4);
    try expect(!std.mem.eql(u8, "#ff8800", written(accent)));
}

test "a scene's name half typed is there again, with its field open" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    const scenes = &preview.scenes_sheet;
    preview.openSheet(.scenes);
    try editor.frames(6);
    scenes.renaming = 0;
    write(&scenes.rename_buffer, "scenes/the-cave");
    try editor.frames(4);
    try expect(editor.physical(scenes_sheet.name_field_tag) != null);
    // The step about levels is on this very sheet.
    for ([_][]const u8{ "tripo", "levels" }) |feature| {
        errdefer std.debug.print("after \"{s}\"\n", .{feature});
        try editor.showFeature(feature);
        try editor.key(.escape);
        try editor.frames(6);
        try expectEqual(@as(?feature_door.Sheet, .scenes), preview.openedSheet());
        try expectEqual(@as(?usize, 0), scenes.renaming);
        try expectEqualStrings("scenes/the-cave", written(&scenes.rename_buffer));
        try expect(editor.physical(scenes_sheet.name_field_tag) != null);
    }
}

test "the key bindings are searched for the same words again, though Settings shows them too" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    preview.openInput("jump");
    try editor.frames(6);
    // A key was asked for, and that is given up.
    try editor.click(input_sheet.first_binding_tag);
    try expect(preview.input.isListening());
    try editor.showFeature("tripo");
    try expect(!preview.input.isListening());
    try editor.key(.escape);
    try editor.frames(6);
    try expectEqual(@as(?feature_door.Sheet, .input), preview.openedSheet());
    try expectEqualStrings("jump", written(&preview.input.filter));
}

test "a merge keeps its page and what was chosen there" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    const merge = &preview.merge_sheet;
    preview.lane_views = try lane_views_demo.uiDumpViews(allocator, editor.session.io, editor.session.project.root);
    const demo: *lane_views_demo.Demo = @ptrCast(@alignCast(preview.lane_views.?.source.ctx));
    demo.merge_conflicts = 2;
    try editor.frames(8);
    preview.openMergeSheet("fox-flee");
    try editor.frames(12);
    try expectEqual(.parts, merge.page);
    merge.page = .conflicts;
    try editor.frames(4);
    try expect(merge.isOpen());
    try editor.showFeature("tripo");
    try expect(!merge.isOpen());
    try editor.key(.escape);
    try editor.frames(6);
    try expect(merge.isOpen());
    try expectEqual(.conflicts, merge.page);
    try expect(merge.answer != null);
}

/// A release as the build leaves it on the Publish sheet.
fn builtReport() !api.PublishReport {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    const artefacts = try arena.allocator().dupe(api.PublishArtefact, &.{.{
        .kind = .share_zip,
        .target = .windows,
        .path = "/games/sky-jumper/dist/releases/0.1.0/SkyJumper-0.1.0-windows.zip",
        .size = 48_000_000,
        .uploads = true,
    }});
    return .{
        .arena = arena,
        .name = "SkyJumper",
        .version = "0.1.0",
        .previous_version = "",
        .tag = "v0.1.0",
        .checkpoint = "",
        .folder = "/games/sky-jumper/dist/releases/0.1.0",
        .changelog = &.{},
        .launcher = "",
        .launcher_mode = "ReleaseFast",
        .artefacts = artefacts,
        .skipped = &.{},
        .warnings = &.{},
    };
}

test "Show me on the offer after a build points at the itch.io field, and what was built and typed there stays" {
    var state: tips.State = .{};
    const editor = try openEditor();
    defer editor.destroy();
    const chat = &editor.scene.chat;
    const sheet = &editor.scene.preview.publish_sheet;
    editor.endTurn();
    chat.tip_watch = .{ .state = &state };
    editor.scene.preview.openSheet(.publish);
    try editor.frames(8);
    write(&sheet.itch_buffer, "somebody/sky-jumper");
    sheet.report = try builtReport();
    tip_line.noteBuilt(chat);
    try editor.frames(8);
    try editor.picture("offer-after-build");
    try editor.click(tip_line.show_tag);
    try editor.settleStep();
    try editor.picture("offer-after-build-shown");
    // On the same sheet, at the field the offer speaks of.
    try expect(sheet.open);
    const field = editor.logical(editor.physical(publish_sheet.itch_field_tag) orelse return error.NoField);
    try expect(field.overlaps(editor.walk().last_target orelse return error.PointsAtNothing));
    try expect(try editor.bubbleSays("itch.io"));
    try editor.key(.escape);
    try editor.frames(6);
    try expect(sheet.open);
    try expect(sheet.report != null);
    try expectEqualStrings("somebody/sky-jumper", written(&sheet.itch_buffer));
    // Opened anew by hand it speaks of this build no more.
    editor.scene.preview.closeSheets();
    editor.scene.preview.openSheet(.publish);
    try expect(sheet.report == null);
}

// ─── "Show me around" ───────────────────────────────────────────────────────

test "Show me around starts at something of the page it stands on, and stays with that page" {
    const editor = try openEditor();
    defer editor.destroy();
    var wrong: usize = 0;
    inline for (comptime std.enums.values(features.Area)) |area| {
        editor.scene.preview.openSheet(.features);
        try editor.frames(6);
        try editor.click("features.page." ++ @tagName(area));
        try editor.frames(4);
        try editor.click(features_sheet.around_tag);
        try editor.settleStep();
        const count = editor.walk().count();
        try expect(count >= 2);
        // zigame itself: the first tour is about the window.
        if (area != .zigame) for (0..count) |index| {
            const step = editor.walk().step().?;
            if (step.about().area != area) {
                std.debug.print("\"{s}\" shows \"{s}\", which is of \"{s}\"\n", .{ area.title(), step.title, step.about().area.title() });
                wrong += 1;
            }
            if (index + 1 < count) editor.walk().next();
        };
        editor.walk().dismiss();
        try editor.frames(4);
        // The list is back, on that page.
        try expect(editor.scene.preview.features_sheet.open);
        try expectEqual(area, editor.scene.preview.features_sheet.page.area);
    }
    try expectEqual(0, wrong);
}

// ─── The chat box after it ──────────────────────────────────────────────────

test "after Put this in the chat the next letter goes into the chat box, also with a sheet that came back" {
    const editor = try openEditor();
    defer editor.destroy();
    const preview = &editor.scene.preview;
    const ask = features.find("sounds").?.ask;
    for ([_]?feature_door.Sheet{ null, .camera }) |up| {
        errdefer std.debug.print("with {?} up\n", .{up});
        preview.closeSheets();
        @memset(&editor.scene.chat.composer_buffer, 0);
        if (up) |sheet| preview.openSheet(sheet);
        try editor.frames(4);
        try editor.showFeature("sounds");
        try editor.click(tour.offer_tag);
        try editor.frames(4);
        try expectEqual(up, preview.openedSheet());
        try expect(editor.scene.ctx.text_input_active);
        try editor.typeText("quietly");
        try expect(std.mem.startsWith(u8, editor.typedIn(), ask));
        try expect(std.mem.endsWith(u8, editor.typedIn(), "quietly"));
    }
}

test "a sentence that finds no room in the chat box says so, and what is written there stays" {
    const editor = try openEditor();
    defer editor.destroy();
    const chat = &editor.scene.chat;
    editor.endTurn();
    const room = 20;
    @memset(chat.composer_buffer[0 .. chat.composer_buffer.len - room], 'a');
    @memset(chat.composer_buffer[chat.composer_buffer.len - room ..], 0);
    const before = editor.typedIn().len;
    for (0..2) |_| {
        const messages = chat.convo.count();
        try editor.showFeature("sounds");
        try editor.click(tour.offer_tag);
        try editor.frames(4);
        try expectEqual(before, editor.typedIn().len);
        const last = chat.convo.entries.items[chat.convo.count() - 1];
        try expectEqualStrings(chat_composer.no_room, last.system.text);
        // Said once, however often it is tried.
        try expect(chat.convo.count() <= messages + 1);
    }
}
