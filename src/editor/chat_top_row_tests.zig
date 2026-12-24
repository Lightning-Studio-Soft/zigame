//! **The chat column's top is one slim row** (docs/EDITOR.md → "The chat"):
//! Undo, Redo and the history button on the left, the agent's state dim
//! beside them, and the conversation right under it. The checkpoints are a
//! popover timeline off the history button, not two lines of chips and
//! captions over every conversation.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const sdl3 = @import("sdl3");
const layout = @import("layout.zig");
const ui_dump = @import("ui_dump.zig");
const chat_pane = @import("chat_pane.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The editor's panes over a fresh git-backed project: a history of its own,
/// so the checkpoint controls are drawn.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "sandbox3d", "Top row", .{ .git = true });
        project.deinit();
        self.session = try ops.Session.open(allocator, blocking_io.io(), root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.scene = try ui_dump.Scene.create(allocator, harness, self.session);
        self.harness = harness;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.scene.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn clickTag(self: *Fixture, tag: []const u8) !void {
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.scene.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.scene.draw();
        try self.harness.close();
        try self.settle(4);
    }

    /// Whether the history button's tooltip is drawn this frame.
    fn historyTipShown(self: *Fixture) !bool {
        var dump = try ui_dump.captureUi(allocator, self.harness, self.scene, .{ .pane = .shell, .scale = self.harness.scale });
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            // "Checkpoints — now at …" (the timeline's own title is the word alone).
            if (widget.visible and std.mem.startsWith(u8, widget.text, "Checkpoints — ")) return true;
        }
        return false;
    }

    /// Rest the pointer on the history button past the tooltip's delay.
    fn restOnHistory(self: *Fixture) !void {
        try self.harness.open();
        try self.harness.moveToTag(chat_pane.history_button_tag);
        self.scene.draw();
        try self.harness.close();
        try self.settle(30);
    }

    /// A tag's rect in logical pixels this frame, or null when it is not drawn.
    fn rectOf(self: *Fixture, tag: []const u8) !?dvui.Rect {
        try self.harness.open();
        self.scene.draw();
        const found = dvui.tagGet(tag);
        const rect: ?dvui.Rect = if (found) |seen|
            (if (seen.visible) dvui.windowRectScale().rectFromPhysical(seen.rect) else null)
        else
            null;
        try self.harness.close();
        return rect;
    }
};

fn open(scale: f32) !Harness {
    const width: u32 = @intFromFloat(@round(1400 * scale));
    const height: u32 = @intFromFloat(@round(860 * scale));
    var harness = try harness_mod.openShared(allocator, width, height);
    harness.scale = scale;
    harness.fixed_clock = true;
    return harness;
}

test "the chat's top is one slim row: the conversation starts within one row of the column's top, at 1.0 and 1.75" {
    for (ui_dump.scales) |scale| {
        var harness = try open(scale);
        defer harness.deinit();
        const fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(ui_dump.Run.settle_frames);

        const messages = (try fixture.rectOf(chat_pane.messages_tag)) orelse return error.NoMessages;
        const row_seen = try fixture.rectOf(chat_pane.top_row_tag);
        // The window's frame (two hairlines), then the one row: a control
        // and its padding. Nothing else sits over the conversation.
        const theme = ds.tokens.current;
        const one_row = layout.control_height + 2 * layout.snapAt(theme.space_xs, scale) + 2 * theme.border_width;
        const row_height: f32 = if (row_seen) |seen| seen.h else -1;
        if (row_seen == null or messages.y > one_row + 4 or row_height > one_row) {
            std.debug.print("  @{d}: the conversation starts {d} px down (one row is {d}); the top row is {d} tall\n", .{ scale, messages.y, one_row, row_height });
            return error.TopIsNotOneRow;
        }
        const row = row_seen.?;
        // Undo, Redo and the history button are all in it.
        for ([_][]const u8{ chat_pane.undo_tag, chat_pane.redo_tag, chat_pane.history_button_tag }) |tag| {
            const rect = (try fixture.rectOf(tag)) orelse return error.ControlMissing;
            try expect(rect.y >= row.y and rect.y + rect.h <= row.y + row.h + 0.5);
        }
    }
}

test "the slim top row's history button opens the timeline popover; its row and All history reach the /history sheet; Esc closes it" {
    var harness = try open(1.75);
    defer harness.deinit();
    const fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(ui_dump.Run.settle_frames);

    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) == null);
    try fixture.clickTag(chat_pane.history_button_tag);
    const popover = (try fixture.rectOf(chat_pane.history_popover_tag)) orelse return error.NoPopover;
    // Under the button, inside the window.
    const button = (try fixture.rectOf(chat_pane.history_button_tag)).?;
    try expect(popover.y >= button.y + button.h - 0.5);
    try expect((try fixture.rectOf(chat_pane.history_row_tags[0])) != null);

    // The checkpoint the tree is in opens the whole history, as its chip did.
    try fixture.clickTag(chat_pane.history_row_tags[0]);
    try expect(fixture.scene.chat.sheet != null);
    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) == null);
    fixture.scene.chat.sheet = null;
    try fixture.settle(3);

    // "All history…" opens it too.
    try fixture.clickTag(chat_pane.history_button_tag);
    try fixture.clickTag(chat_pane.history_all_tag);
    try expect(fixture.scene.chat.sheet != null);
    fixture.scene.chat.sheet = null;
    try fixture.settle(3);

    // Esc closes the popover and nothing else.
    try fixture.clickTag(chat_pane.history_button_tag);
    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) != null);
    try harness.open();
    try harness.pressKey(.escape);
    fixture.scene.draw();
    try harness.close();
    try fixture.settle(3);
    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) == null);
}

test "the open timeline has no tooltip behind it, and a tooltip goes when the pointer leaves the window" {
    var harness = try open(1.75);
    defer harness.deinit();
    const fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(ui_dump.Run.settle_frames);

    try fixture.restOnHistory();
    try expect(try fixture.historyTipShown());

    // A click opens the timeline with the pointer still on the button.
    try fixture.clickTag(chat_pane.history_button_tag);
    try fixture.settle(30);
    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) != null);
    try expect(!try fixture.historyTipShown());
    try fixture.clickTag(chat_pane.history_button_tag);
    try fixture.settle(30);
    try expect((try fixture.rectOf(chat_pane.history_popover_tag)) == null);

    // Out of the window without crossing anything else in it: the window
    // system's leave event, through the door the editor's own events take.
    try fixture.restOnHistory();
    try expect(try fixture.historyTipShown());
    try sdl3.init(.{ .events = true });
    defer sdl3.quit(.{ .events = true });
    try sdl3.events.push(.{ .window_mouse_leave = .{ .common = .{ .timestamp = 0 }, .id = 0 } });
    try harness.open();
    harness.overlay.platform.addAllEvents(&harness.overlay.win);
    fixture.scene.draw();
    try harness.close();
    try fixture.settle(3);
    try expect(!try fixture.historyTipShown());
}
