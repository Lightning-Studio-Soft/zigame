//! **Words typed after a `/` command**, through the real chat into the sheet that
//! searches for them. A search field holds a few dozen bytes and a letter can be up
//! to four of them; dvui stops the editor over a field that ends inside one.
const std = @import("std");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Command = enum {
    features,
    input,
    assets,
    history,

    /// What the search field of the sheet that is up holds; null with none up.
    fn field(command: Command, editor: *Editor) ?[]const u8 {
        const preview = &editor.scene.preview;
        return switch (command) {
            .features => if (preview.features_sheet.open) preview.features_sheet.text() else null,
            .input => if (preview.input.open) std.mem.sliceTo(&preview.input.filter, 0) else null,
            .assets => if (preview.assets.open) preview.assets.filterText() else null,
            .history => if (editor.scene.chat.sheet) |*sheet| std.mem.sliceTo(&sheet.filter, 0) else null,
        };
    }
};

/// `/command words`, drawn, and what its field holds then.
fn checkCut(editor: *Editor, command: Command, words: []const u8) !void {
    errdefer std.debug.print("after /{s} {s}\n", .{ @tagName(command), words });
    const line = try std.fmt.allocPrint(allocator, "/{s} {s}", .{ @tagName(command), words });
    defer allocator.free(line);
    editor.scene.chat.runLine(line);
    try editor.frames(4);
    const held = command.field(editor) orelse return error.NoSheet;
    try expect(std.unicode.utf8ValidateSlice(held));
    // All it has room for, and nothing else.
    try expect(held.len >= 40 and std.mem.startsWith(u8, words, held));
}

test "chat_commands: a search too long for its field ends before a letter, whichever command it follows" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(allocator);
    for (std.enums.values(Command)) |command| {
        try checkCut(editor, command, "ajouter des sons quand le héros ramasse une pièce dorée");
        // The field ends at every place inside a letter of two, three and four bytes.
        for ([_][]const u8{ "é", "日", "🎮" }) |letter| for (0..letter.len) |before| {
            words.clearRetainingCapacity();
            for (0..before) |_| try words.append(allocator, 'a');
            for (0..40) |_| try words.appendSlice(allocator, letter);
            try checkCut(editor, command, words.items);
        };
    }
}
