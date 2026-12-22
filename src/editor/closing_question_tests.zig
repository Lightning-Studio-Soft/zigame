//! **The dialog of a close that could not save** (`closing_question.zig`), over
//! the editor's two panes: when it comes and when it does not, its keys and its
//! clicks, what it keeps from the window behind it, and what each answer does
//! to the work. The scene's file is made impossible to write by a folder in
//! its place.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const theme_dvui = @import("theme_dvui.zig");
const headless = @import("../gpu/headless.zig");
const closing_question = @import("closing_question.zig");
const scene_ops = @import("../ops/scene_ops.zig");
const restart = @import("../package/update_engine_run.zig").restart;

const Question = closing_question.Question;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const main_scene = "scenes/main.json";

/// Both panes over a new project whose scene has one entity.
const Editor = struct {
    tmp: std.testing.TmpDir,
    harness: harness_mod.Harness,
    session: *ops.Session,
    scene: ui_dump.Scene,
    /// The scene's file while a folder stands in its place.
    blocked: ?[]u8 = null,

    fn open(self: *Editor, scale: f32) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .harness = undefined, .session = undefined, .scene = undefined };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try self.tmp.dir.realPath(io, &buffer)];
        var made = try ops.Project.createWithOptions(allocator, root, "platformer", "Closing", .{ .git = false });
        made.deinit();
        self.harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(720 * scale));
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.session = try ops.Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.scene = try .init(allocator, &self.harness, self.session);
        self.scene.live_preview = true;
        self.scene.claim_window_keys = true;
        try self.harness.settle(&self.scene, 4);
    }

    fn close(self: *Editor) void {
        if (self.blocked) |text| allocator.free(text);
        self.scene.deinit();
        self.session.deinit();
        self.harness.deinit();
        self.tmp.cleanup();
    }

    /// A person's edit, which the wait for a quiet moment still holds.
    fn edit(self: *Editor, name: []const u8) !@import("../ops/api.zig").Entity {
        const made = try self.session.ops().spawn(.{ .name = name });
        self.scene.preview.recordDirectEdit("Added an entity");
        try expect(self.scene.preview.pending.isPending());
        return made;
    }

    fn block(self: *Editor) !void {
        self.blocked = try self.onDisk();
        try self.tmp.dir.deleteFile(io, main_scene);
        try self.tmp.dir.createDirPath(io, main_scene);
    }

    fn unblock(self: *Editor) !void {
        const text = self.blocked.?;
        self.blocked = null;
        defer allocator.free(text);
        try self.tmp.dir.deleteDir(io, main_scene);
        try self.tmp.dir.writeFile(io, .{ .sub_path = main_scene, .data = text });
    }

    fn onDisk(self: *Editor) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, main_scene, allocator, .limited(1 << 22));
    }

    fn holds(self: *Editor, name: []const u8) !bool {
        const text = try self.onDisk();
        defer allocator.free(text);
        return std.mem.indexOf(u8, text, name) != null;
    }

    /// The dialog up, over a hand edit that could not be saved.
    fn ask(self: *Editor) !void {
        try self.block();
        try expect(!closing_question.asked(&self.scene, .person));
        try self.harness.settle(&self.scene, 16);
        try expect(self.scene.closing.open);
    }

    /// One frame with `code` pressed, then the frame loop's look at the answer.
    fn key(self: *Editor, code: dvui.enums.Key) !bool {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.scene.draw();
        try self.harness.close();
        return self.look();
    }

    fn look(self: *Editor) !bool {
        const closes = closing_question.answered(&self.scene);
        if (!closes) try self.harness.settle(&self.scene, 16);
        return closes;
    }

    /// The rect of the widget tagged `tag`, null when it is not drawn.
    fn find(self: *Editor, tag: []const u8) !?dvui.Rect.Physical {
        try self.harness.open();
        self.scene.draw();
        const found = dvui.tagGet(tag);
        try self.harness.close();
        const data = found orelse return null;
        return if (data.visible) data.rect else null;
    }

    /// The whole frame as a picture under `.zig-cache/ui-review/`.
    fn picture(self: *Editor, name: []const u8, scale: f32) !void {
        const device = self.harness.device;
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &self.harness.target);
        defer allocator.free(pixels);
        var buffer: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, ".zig-cache/ui-review/{s}@{d:.2}.png", .{ name, scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = self.harness.width, .height = self.harness.height }, path);
    }

    fn click(self: *Editor, tag: []const u8) !bool {
        const rect = (try self.find(tag)) orelse return error.TagNotFound;
        try self.harness.clickAt(&self.scene, rect.center().x, rect.center().y);
        return self.look();
    }
};

test "a close with a hand edit still waiting saves it and asks nothing" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try expect(closing_question.asked(&editor.scene, .person));
    try expect(!editor.scene.closing.open);
    try expect(try editor.holds("Just added"));
    // Its checkpoint is still to be made, once the window is gone.
    try expect(editor.scene.preview.pending.isPending());
}

test "with nothing unsaved a close asks nothing and writes nothing, whatever the scene's file is" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    try editor.block();
    try expect(closing_question.asked(&editor.scene, .person));
    try expect(!editor.scene.closing.open);
}

test "a save that fails keeps the editor open and asks: Enter tries again, and closes once it works" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try editor.ask();
    try expect((try editor.find(Question.tag)) != null);
    try expectEqualStrings(main_scene, editor.scene.closing.why.path());
    // Try again has the keyboard, with nothing pressed before.
    try expect(!try editor.key(.enter));
    try expectEqual(1, editor.scene.closing.tries);
    try expect(editor.scene.closing.open);
    try editor.unblock();
    try expect(try editor.key(.enter));
    try expect(try editor.holds("Just added"));
    try expect(editor.scene.preview.pending.isPending());
}

test "Esc, Cancel and a click beside the dialog all go back to the editor with the edit still there" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    defer restart.clear();
    const made = try editor.edit("Just added");
    try editor.ask();
    restart.request();
    try expect(!try editor.key(.escape));
    try expect(!editor.scene.closing.open);
    try expect((try editor.find(Question.tag)) == null);
    // The update's restart waits for its own click again.
    try expect(!restart.isRequested());
    try expectEqualStrings("Just added", editor.session.world.getName(made).?);

    try expect(!closing_question.asked(&editor.scene, .person));
    try editor.harness.settle(&editor.scene, 16);
    try expect(!try editor.click(Question.cancel_tag));
    try expect(!editor.scene.closing.open);

    try expect(!closing_question.asked(&editor.scene, .person));
    try editor.harness.settle(&editor.scene, 16);
    try editor.harness.clickAt(&editor.scene, 40, 600);
    try expect(!try editor.look());
    try expect(!editor.scene.closing.open);

    // And the next close still knows it is not saved.
    try editor.unblock();
    try expect(closing_question.asked(&editor.scene, .person));
    try expect(try editor.holds("Just added"));
}

test "Close without saving closes, and no checkpoint claims the edit" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try editor.ask();
    try expect(try editor.click(Question.close_tag));
    try expect(!editor.scene.preview.pending.isPending());
    // The teardown does not try the save again.
    try editor.unblock();
    closing_question.settle(&editor.scene);
    try expect(!try editor.holds("Just added"));
}

test "a second click on the X with the dialog up changes nothing; a signal closes" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try editor.ask();
    _ = try editor.key(.enter);
    const before = editor.scene.closing;
    try expect(!closing_question.asked(&editor.scene, .person));
    try expect(std.meta.eql(before, editor.scene.closing));
    // The editor draws its own X on Windows and Linux: a click on it is a
    // click beside the dialog, and is no Cancel.
    try editor.harness.clickAt(&editor.scene, 1260, 20);
    try expect(!try editor.look());
    try expect(editor.scene.closing.open);
    try expect(closing_question.asked(&editor.scene, .system));
}

test "a signal, or a scripted editor, is never asked, and what can be saved is" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try editor.block();
    try expect(closing_question.asked(&editor.scene, .system));
    try expect(!editor.scene.closing.open);
    editor.scene.closing = .{};
    try editor.unblock();
    _ = try editor.edit("Added after");
    try expect(closing_question.asked(&editor.scene, .system));
    try expect(try editor.holds("Added after"));
}

test "a project opened to be read only is closed without a question" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    _ = try editor.edit("Just added");
    try editor.block();
    editor.session.project.side_files = false;
    try expect(closing_question.asked(&editor.scene, .person));
}

test "while the game plays, what is saved is the scene as it was when Play was pressed, with one scene and with several" {
    for ([_]bool{ false, true }) |several| {
        var editor: Editor = undefined;
        try editor.open(1);
        defer editor.close();
        if (several) {
            try editor.tmp.dir.writeFile(io, .{ .sub_path = "scenes/second.json", .data = "{\"zigame_scene\":1,\"entities\":[]}" });
            _ = try scene_ops.loadAdditive(editor.session, "scenes/second.json");
        }
        _ = try editor.edit("Before Play");
        try editor.block();
        // Its own save fails, and Play starts.
        editor.scene.preview.flushCheckpoint();
        try editor.session.ops().setPlayState(.playing);
        _ = try editor.session.ops().spawn(.{ .name = "Made by the game" });
        try editor.unblock();
        try expect(closing_question.asked(&editor.scene, .person));
        try expect(try editor.holds("Before Play"));
        try expect(!try editor.holds("Made by the game"));
    }
}

test "what is behind the dialog hears no key and no click, and is as it was after Cancel" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    const made = try editor.edit("Just added");
    editor.scene.preview.drawer.state.selection.set(made);
    editor.scene.preview.openSettings();
    try editor.harness.settle(&editor.scene, 16);
    try editor.ask();
    // Delete deletes the selection, and Ctrl+P plays, from anywhere else.
    try expect(!try editor.key(.delete));
    try editor.harness.open();
    try editor.harness.pressKeyMod(.p, .lcontrol);
    editor.scene.draw();
    try editor.harness.close();
    try expect(editor.session.world.getName(made) != null);
    try expectEqual(.stopped, editor.session.play_state);
    try expect(editor.scene.closing.open);
    // Tab stays among the dialog's three buttons.
    for (0..4) |_| {
        try expect(!try editor.key(.tab));
        const window = editor.harness.window();
        const at = window.subwindows.focused_id;
        try expect(at != window.data().id);
    }
    try expect(!try editor.key(.escape));
    // One sheet, one Esc: Settings is still there.
    try expect(editor.scene.preview.settings_sheet.open);
}

test "a save by itself that fails is said in the chat once, and so is the one that works again" {
    var editor: Editor = undefined;
    try editor.open(1);
    defer editor.close();
    const count = editor.scene.chat.convo.count();
    closing_question.tellSaves(&editor.scene);
    try expectEqual(count, editor.scene.chat.convo.count());
    try editor.block();
    for (0..3) |_| {
        _ = try editor.edit("Just added");
        editor.scene.preview.flushCheckpoint();
        closing_question.tellSaves(&editor.scene);
        closing_question.tellSaves(&editor.scene);
    }
    try expectEqual(count + 1, editor.scene.chat.convo.count());
    try expect(std.mem.startsWith(u8, lastLine(&editor), "The scene “main” could not be saved. Its file could not be read"));
    try editor.unblock();
    _ = try editor.edit("Just added");
    editor.scene.preview.flushCheckpoint();
    for (0..2) |_| closing_question.tellSaves(&editor.scene);
    try expectEqual(count + 2, editor.scene.chat.convo.count());
    try expectEqualStrings("The scene is saved again.", lastLine(&editor));
}

fn lastLine(editor: *Editor) []const u8 {
    const entries = editor.scene.chat.convo.entries.items;
    return entries[entries.len - 1].system.text;
}

test "the dialog and the chat's line are drawn whole, at 100 % and at 175 %, over a backdrop that is blurred" {
    defer theme_dvui.setBackdropCapture(null);
    theme_dvui.setBackdropCapture(true);
    for ([_]f32{ 1, 1.75 }) |scale| {
        var editor: Editor = undefined;
        try editor.open(scale);
        defer editor.close();
        _ = try editor.edit("Just added");
        try editor.block();
        editor.scene.preview.flushCheckpoint();
        closing_question.tellSaves(&editor.scene);
        try editor.harness.settle(&editor.scene, 24);
        try editor.picture("closing-chat-line", scale);
        try editor.unblock();
        try editor.ask();
        try editor.harness.settle(&editor.scene, 24);
        try editor.picture("closing-dialog", scale);
        const dialog = (try editor.find(Question.tag)).?;
        for ([_][]const u8{ Question.try_tag, Question.close_tag, Question.cancel_tag }) |tag| {
            const button = (try editor.find(tag)) orelse return error.ButtonNotDrawn;
            try expect(dialog.contains(button.topLeft()) and dialog.contains(button.bottomRight()));
        }
        var result = try editor.harness.lintUi(&editor.scene, allocator);
        defer result.dump.deinit();
        defer result.findings.deinit();
        for (result.findings.items) |finding| {
            if (std.mem.indexOf(u8, finding.src_file, "closing_question") == null) continue;
            std.debug.print("{s}\n", .{finding.message});
            return error.LintFinding;
        }
    }
}
