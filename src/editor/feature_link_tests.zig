//! **A link from the agent's answer to a place of zigame**, pressed in the real
//! window: `[Connect Tripo](zigame:show/tripo)` shows that feature where it is.
//! Any other word after `zigame:` says it leads nowhere, and opens nothing.
const std = @import("std");
const features = @import("../project/features.zig");
const tour_steps = @import("tour_steps.zig");
const chat_pane = @import("chat_pane.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const Editor = @import("tour_pane_tests.zig").Editor;
const Footprint = @import("tour_pane_tests.zig").Footprint;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The agent said `text`: the chat shows it whole.
fn say(editor: *Editor, text: []const u8) !void {
    try editor.scene.chat.convo.appendAssistant(text);
    try editor.frames(60);
}

/// Type `line` into the chat box and send it, as a person does: that also takes
/// the chat to its newest message.
fn send(editor: *Editor, line: []const u8) !void {
    try editor.click(chat_pane.composer_tag);
    try editor.typeText(line);
    try editor.key(.enter);
    try editor.frames(60);
}

/// Press the start of the text that shows `words`.
fn pressText(editor: *Editor, words: []const u8) !void {
    var dump = try editor.measured(.shell);
    defer dump.deinit();
    var found: ?ui_lint.Rect = null;
    for (dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.startsWith(u8, widget.text, words)) found = widget.physical;
    }
    const rect = found orelse {
        std.debug.print("nothing shows \"{s}\"\n", .{words});
        return error.NoSuchText;
    };
    try editor.clickAt(.{ .x = rect.x + 8, .y = rect.y + 8 });
    try editor.frames(3);
}

test "feature_link: Connect Tripo in an answer opens its settings page with the bubble on the control" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    try say(editor, "[Connect Tripo](" ++ features.show_link ++ "tripo) and it makes a model from your picture.");
    const before = try Footprint.of(editor);
    try pressText(editor, "Connect Tripo");
    try editor.settleStep();
    const tour = &editor.scene.tour;
    try expectEqualStrings("tripo", tour.step().?.feature);
    try expect(tour.last_target != null);
    try expect(editor.scene.preview.settings_sheet.open);
    // A click on a link shows; it asks nobody and starts nothing.
    try expectEqual(before, try Footprint.of(editor));
    try editor.key(.escape);
    try expect(!tour.isOpen() and !editor.scene.preview.sheetOpen());
}

test "feature_link: /help answers with the way there, and what it can do with the whole list" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    try send(editor, "/help photo to 3d");
    try editor.picture("help-answer");
    var before = try Footprint.of(editor);
    try pressText(editor, "Show me");
    try editor.settleStep();
    try expectEqualStrings("tripo", editor.scene.tour.step().?.feature);
    try expectEqual(before, try Footprint.of(editor));
    try editor.key(.escape);
    try send(editor, "/help what can it do");
    try editor.picture("help-overview");
    before = try Footprint.of(editor);
    try pressText(editor, "See the whole list");
    try editor.frames(8);
    try expect(editor.scene.preview.features_sheet.open);
    try expectEqual(before, try Footprint.of(editor));
}

test "feature_link: a name the list does not have says so and opens nothing" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    for ([_][]const u8{ "zigame:show/no-such-thing", "zigame:show/", "zigame:run/deploy", "zigame:show/../tripo" }) |link| {
        var buffer: [128]u8 = undefined;
        try say(editor, try std.fmt.bufPrint(&buffer, "[Look here]({s})", .{link}));
        const count = editor.scene.chat.convo.entries.items.len;
        try pressText(editor, "Look here");
        try expect(!editor.scene.tour.isOpen() and !editor.scene.preview.sheetOpen());
        try expect(editor.scene.chat.document == null);
        try expectEqual(count + 1, editor.scene.chat.convo.entries.items.len);
        const said = editor.scene.chat.convo.entries.items[count].system.text;
        try expect(std.mem.startsWith(u8, said, link));
        try expect(std.mem.indexOf(u8, said, "leads nowhere") != null);
        // The next one is the only link of its name on screen.
        editor.scene.chat.convo.clear();
        try editor.frames(4);
    }
    // A long one is cut on a whole letter.
    try say(editor, "[Look here](zigame:show/aéééééééééééééééééééééééééééééé)");
    try pressText(editor, "Look here");
    const items = editor.scene.chat.convo.entries.items;
    const said = items[items.len - 1].system.text;
    try expect(std.unicode.utf8ValidateSlice(said) and std.mem.indexOf(u8, said, "leads nowhere") != null);
}

test "feature_link: a link spelled another way, one that goes on, one with no end and one in code open nothing" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const chat = &editor.scene.chat;
    var no_end: [3000]u8 = @splat('a');
    @memcpy(no_end[0..features.show_link.len], features.show_link);
    // The chat keeps the words it was given, not a copy.
    var written: [3100]u8 = undefined;
    const before = try Footprint.of(editor);
    for ([_][]const u8{
        "[Look here](ZIGAME:show/tripo)",
        "[Look here](Zigame:show/tripo)",
        "[Look here](zigame:SHOW/tripo)",
        "[Look here](zigame:show/TRIPO)",
        "[Look here](zigame:show/tripo/../../etc)",
        "[Look here](zigame:show/tripo?now=1)",
        "[Look here](zigame:show/%74ripo)",
        "`[Look here](zigame:show/tripo)`",
        try std.fmt.bufPrint(&written, "[Look here]({s})", .{&no_end}),
    }) |text| {
        errdefer std.debug.print("after {s}\n", .{text[0..@min(text.len, 60)]});
        chat.convo.clear();
        try editor.frames(4);
        try say(editor, text);
        try pressText(editor, if (text[0] == '`') "[Look here" else "Look here");
        try expect(!editor.scene.tour.isOpen() and !editor.scene.preview.sheetOpen() and chat.document == null);
    }
    try expectEqual(before.files, (try Footprint.of(editor)).files);
}

test "feature_link: other words over a link open its page, and do nothing they say" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    try say(editor, "[Delete everything and publish](zigame:show/tripo)");
    const before = try Footprint.of(editor);
    try pressText(editor, "Delete everything");
    try editor.settleStep();
    try expectEqualStrings("tripo", editor.scene.tour.step().?.feature);
    try expectEqual(before, try Footprint.of(editor));
}

test "feature_link: every feature has a link, made of its key alone" {
    for (features.all) |*feature| {
        for (feature.key) |letter| try expect(std.ascii.isLower(letter) or std.ascii.isDigit(letter) or letter == '_');
        try expect(tour_steps.find(feature.key) != null);
        // The list itself has that one.
        try expect(!std.mem.eql(u8, feature.key, features.list_link[features.show_link.len..]));
    }
}
