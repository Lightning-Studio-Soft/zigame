//! **"New in 1.1" after an update**: who gets the card, once, and what its button
//! opens. In the real window, with a settings store of the test's own.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes a picture of the card.
const std = @import("std");
const whats_new = @import("whats_new.zig");
const features = @import("../project/features.zig");
const features_sheet = @import("features_sheet.zig");
const settings = @import("settings.zig");
const tips = @import("tips.zig");
const tip_line = @import("tip_line.zig");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;
const Footprint = @import("tour_pane_tests.zig").Footprint;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "whats_new: the card names four things of the newest version" {
    try expectEqual(4, whats_new.best.len);
    for (whats_new.best, 0..) |key, index| {
        errdefer std.debug.print("\"{s}\"\n", .{key});
        const feature = features.find(key) orelse return error.NotInTheList;
        try expect(features_sheet.isNew(feature));
        for (whats_new.best[index + 1 ..]) |other| try expect(!std.mem.eql(u8, key, other));
    }
}

test "whats_new: a person who had an earlier zigame gets it, a first launch never" {
    // 1.0 kept no such key, and its tour was finished or closed.
    try expectEqual(.card, whats_new.due("", true, "1.1"));
    try expectEqual(.keep, whats_new.due("", false, "1.1"));
    // Had already, by this version or by a later one that was gone back from.
    try expectEqual(.nothing, whats_new.due("1.1", true, "1.1"));
    try expectEqual(.nothing, whats_new.due("1.2", true, "1.1"));
    try expectEqual(.card, whats_new.due("1.9", true, "1.10"));
    // A version that brought nothing has no card.
    try expectEqual(.nothing, whats_new.due("", true, null));
}

/// A person's settings as 1.0 left them.
fn after(store: *settings.Store, tour_done: bool) void {
    store.current = .{ .tour_done = tour_done, .news_seen = .{} };
}

fn cardUp(editor: *Editor) bool {
    return editor.physical(whats_new.card_tag) != null;
}

test "whats_new: the card comes once, alone, and opens the sheet on what is new" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    var store: settings.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
    after(&store, true);
    chat.settings_store = &store;

    // Not together with another card.
    chat.update_question = true;
    try editor.frames(ui_dump.Run.settle_frames);
    try expect(!cardUp(editor));
    try expectEqual(0, store.current.news_seen.len);
    chat.update_question = false;
    try editor.frames(30);
    try expect(cardUp(editor));
    // Kept as seen by coming, not by an answer.
    try std.testing.expectEqualStrings(features_sheet.newest().?, store.current.news_seen.slice());

    // An offer waits for it.
    editor.endTurn();
    var state: tips.State = .{};
    chat.tip_watch.state = &state;
    tip_line.noteBuilt(chat);
    try editor.frames(4);
    try expect(editor.physical(tip_line.line_tag) == null);
    chat.tip_watch = .{};

    const before = try Footprint.of(editor);
    try editor.click(whats_new.show_tag);
    try editor.frames(4);
    try expect(!cardUp(editor));
    const sheet = &editor.scene.preview.features_sheet;
    try expect(sheet.open and sheet.page == .new);
    try expectEqual(before, try Footprint.of(editor));

    // The next start has none.
    try editor.key(.escape);
    chat.news_card = .none;
    try editor.frames(8);
    try expect(!cardUp(editor));
}

test "whats_new: the cross closes it, and a first launch keeps the version without a card" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    var store: settings.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
    after(&store, true);
    chat.settings_store = &store;
    try editor.frames(ui_dump.Run.settle_frames);
    // The chat was at its newest message, and the card stands over the first.
    try expect(cardUp(editor));
    try expect(chat.scroll.at == 0 and chat.scroll.end > 100);
    try editor.click(whats_new.close_tag);
    try editor.frames(30);
    try expect(!cardUp(editor) and !editor.scene.preview.sheetOpen());
    try expect(chat.stick_to_bottom and chat.scroll.end - chat.scroll.at < 3);

    after(&store, false);
    try editor.frames(8);
    try expect(!cardUp(editor));
    try std.testing.expectEqualStrings(features_sheet.newest().?, store.current.news_seen.slice());
}

test "whats_new: somebody whose first zigame this is never gets it, with the first launch's cards up while the tour runs" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    var store: settings.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
    after(&store, false);
    chat.settings_store = &store;
    // Every first launch asks this, and the tour is read before it is answered.
    chat.update_question = true;
    try editor.frames(ui_dump.Run.settle_frames);
    store.current.tour_done = true;
    try editor.frames(4);
    chat.update_question = false;
    try editor.frames(30);
    try expect(!cardUp(editor));
    try std.testing.expectEqualStrings(features_sheet.newest().?, store.current.news_seen.slice());
}

test "whats_new: the card fits the chat, at 100 and 175 % and in the smallest window" {
    const Window = struct { width: f32, height: f32, scale: f32 };
    var wrong: usize = 0;
    for ([_]Window{
        .{ .width = 1280, .height = 720, .scale = 1 },
        .{ .width = 1280.0 / 1.75, .height = 720.0 / 1.75, .scale = 1.75 },
        .{ .width = 642, .height = 360, .scale = 1 },
    }) |window| {
        const editor = try Editor.create("sandbox3d", window.width, window.height, window.scale);
        defer editor.destroy();
        var store: settings.Store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        after(&store, true);
        editor.scene.chat.settings_store = &store;
        try editor.frames(ui_dump.Run.settle_frames);
        try expect(cardUp(editor));
        try editor.picture("new-in-this-version");
        var dump = try editor.measured(.chat);
        defer dump.deinit();
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            if (!std.mem.eql(u8, finding.src_file, "whats_new.zig")) continue;
            std.debug.print("{d} x {d}: {s}:{d} {s}: {s}\n", .{ window.width, window.height, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            wrong += 1;
        }
    }
    try expectEqual(0, wrong);
}
