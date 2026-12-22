//! **What closing the editor owes the person's work** (docs/EDITOR.md ->
//! "Closing the editor"). Edits save themselves a moment after they are made,
//! so closing finishes that save: the last hand edit, and what a turn under way
//! did. It asks only when the save fails, and only a person who can answer.
//!
//! `asked` is a close arriving and `answered` the dialog's answer, both from
//! the frame loop; true means the editor closes now. The files are written
//! here, before the window goes. The commits come once it is gone
//! (`ProjectRuntime.destroyIn`).
//!
//! `shell` is the editor's `Shell`, or a test's `ui_dump.Scene`: both hold the
//! session, the two panes and the `Question`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const glass_capture = @import("glass_capture.zig");
const layout = @import("layout.zig");
const motion = @import("motion.zig");
const theme_dvui = @import("theme_dvui.zig");
const title_bar = @import("title_bar.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const preview_pane = @import("preview_pane.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const scene_guard = @import("../ops/scene_guard.zig");
const Unsaved = @import("../ops/unsaved.zig").Unsaved;
const restart = @import("../package/update_engine_run.zig").restart;
const Asker = @import("../platform/close_request.zig").Asker;
const log = @import("../util/log.zig").scoped(.shell);

pub const Answer = enum { try_again, close_anyway, cancel };

/// **A close arrives.** Saves what is not saved yet, and answers whether the
/// editor closes now; when it does not, the dialog is up and says why.
pub fn asked(shell: anytype, asker: Asker) bool {
    // A second click on the X, with the dialog up, changes nothing.
    if (shell.closing.open and asker == .person) return false;
    if (asker == .system) {
        settle(shell);
        return true;
    }
    if (saveOwed(shell)) return true;
    shell.closing.ask();
    return false;
}

/// **The dialog's answer**, once a frame: true when the editor closes now.
pub fn answered(shell: anytype) bool {
    const answer = shell.closing.answer orelse return false;
    shell.closing.answer = null;
    switch (answer) {
        .try_again => {
            if (saveOwed(shell)) return true;
            shell.closing.tries += 1;
            return false;
        },
        .close_anyway => {
            giveUp(shell);
            return true;
        },
        .cancel => {
            shell.closing.open = false;
            // An update waits for the next click on it, not the next close.
            restart.clear();
            return false;
        },
    }
}

/// **Nobody is asked**: what is owed is written, or the log says why it was
/// not. Nothing to do after `asked` or `answered` said the editor closes.
pub fn settle(shell: anytype) void {
    if (shell.closing.settled or saveOwed(shell)) return;
    log.err("the editor closes with changes that were not saved: {s}: {s}", .{ shell.closing.why.path(), shell.closing.why.reason() });
    giveUp(shell);
}

/// **Write what no save has written yet**; false when it did not reach its
/// file. Nothing owed is no work at all. The burst of edits stays pending: its
/// commit is made once the window is gone.
fn saveOwed(shell: anytype) bool {
    const session = shell.session;
    const by_hand = shell.preview.pending.isPending() or scene_guard.unsaved(session) != null;
    const turn = shell.chat.mode == .live and shell.chat.isBusy();
    if (by_hand or turn) {
        // Several loaded scenes are the running game's while it plays; what is
        // saved is what Stop goes back to.
        if (session.play_state != .stopped and session.scene_set.count > 1) shell.preview.stopPlay();
        if (!checkpoint_ops.saveForClosing(session, by_hand)) {
            shell.closing.why = if (scene_guard.unsaved(session)) |why| why.* else .{};
            return false;
        }
    }
    shell.closing.settled = true;
    return true;
}

/// The editor closes without that save: no commit may claim the edit.
fn giveUp(shell: anytype) void {
    shell.preview.pending = .{};
    shell.closing.settled = true;
}

/// **A save by itself that fails is said in the chat**, once until one works,
/// and that one is said too. Once a frame.
pub fn tellSaves(shell: anytype) void {
    const failed = scene_guard.unsaved(shell.session);
    if ((failed != null) == shell.closing.told) return;
    shell.closing.told = failed != null;
    const convo = &shell.chat.convo;
    var buffer: [320]u8 = undefined;
    (if (failed) |why|
        convo.appendSystemFmt("{s}. {s} The next change tries again, and so does {s}+S.", .{ headline(why, &buffer), why.reason(), @import("shortcuts.zig").primary_name })
    else
        convo.appendSystemFmt("The scene is saved again.", .{})) catch |err| log.warn("the chat could not say how the save went: {s}", .{@errorName(err)});
}

/// What happened, with the scene's name, in `buffer`.
fn headline(why: *const Unsaved, buffer: []u8) []const u8 {
    const name = std.fs.path.stem(std.fs.path.basename(why.path()));
    const plain = "The scene could not be saved";
    if (name.len == 0) return plain;
    return std.fmt.bufPrint(buffer, "The scene “{s}” could not be saved", .{name}) catch plain;
}

fn wholeWindow() dvui.Rect {
    return .cast(dvui.windowRect());
}

/// The dialog, which the shell draws over the whole window.
pub const Question = struct {
    open: bool = false,
    answer: ?Answer = null,
    /// Everything owed was written, or given up.
    settled: bool = false,
    /// The chat has said that a save failed (`tellSaves`).
    told: bool = false,
    why: Unsaved = .{},
    /// Times Try again failed too.
    tries: u32 = 0,
    /// The dialog has yet to take the keyboard.
    focus_owed: bool = false,
    /// The content's height, measured in the settle pass.
    content_height: f32 = 120,

    pub const tag = "closing.dialog";
    pub const scrim_tag = "closing.scrim";
    pub const try_tag = "closing.try";
    pub const close_tag = "closing.close";
    pub const cancel_tag = "closing.cancel";
    const width: f32 = 440;

    fn ask(self: *Question) void {
        self.open = true;
        self.answer = null;
        self.tries = 0;
        self.focus_owed = true;
    }

    /// **Draw the editor's window, and the dialog over it.** `window.draw()` is
    /// everything else there is.
    pub fn over(self: *Question, window: anytype) void {
        const held = self.hold();
        // What the window is drawn inside, so the dialog's backdrop has it to
        // blur; no capture while there is no dialog.
        var plan = ds.glassScene(@src()).witness(0);
        if (self.open and theme_dvui.backdropCapture()) plan = plan.rect(wholeWindow());
        const backdrop = glass_capture.begin(plan);
        window.draw();
        self.draw(backdrop.handle, held);
        backdrop.end();
    }

    /// This frame's events, kept from the window while the dialog is up: its
    /// shortcuts are read with no regard to where the keyboard is, and Delete
    /// deletes. `draw` gives them back to the dialog.
    fn hold(self: *const Question) []const u16 {
        if (!self.open) return &.{};
        const events = dvui.events();
        const kept = dvui.currentWindow().arena().alloc(u16, events.len) catch return &.{};
        var count: usize = 0;
        for (events, 0..) |*event, index| {
            if (event.handled or index > std.math.maxInt(u16)) continue;
            event.handled = true;
            kept[count] = @intCast(index);
            count += 1;
        }
        return kept[0..count];
    }

    fn draw(self: *Question, backdrop: ds.GlassSceneHandle, held: []const u16) void {
        const area = wholeWindow();
        _ = ds.scrim(@src()).rect(area).scene(backdrop).open(self.open).tag(scrim_tag).draw();
        const presence = motion.present("closing_question", self.open, .sheet) orelse return;
        const events = dvui.events();
        for (held) |index| events[index].handled = false;
        {
            const fade = ds.appear(presence);
            defer fade.end();
            self.drawDialog(fade.lift(area));
        }
        if (!self.open) return;
        keyboard_focus.drawRing();
        // What the dialog did not take is nobody's.
        for (held) |index| events[index].handled = true;
    }

    fn drawDialog(self: *Question, area: dvui.Rect) void {
        const theme = ds.tokens.current;
        const padding = layout.snap(theme.space_lg);
        const rect = preview_pane.sheetRect(area, width, self.content_height + 2 * padding + 2);
        var sheet = ds.glass(@src()).rect(rect).solid(true).tag(tag).padding(padding).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        const floater = sheet.floater orelse return;
        if (self.open) self.takeEvents(floater.data().rectScale().r);
        {
            var content = dvui.box(@src(), .{ .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
            const id = content.data().id;
            self.drawWords();
            self.drawButtons();
            content.deinit();
            if (dvui.minSizeGet(id)) |size| self.content_height = size.h;
        }
        if (!self.focus_owed) return;
        // Whatever held the pointer or the keyboard behind it lets go.
        const first = dvui.tagGet(try_tag) orelse return;
        dvui.captureMouse(null, 0);
        dvui.focusSubwindow(floater.data().id, null);
        dvui.focusWidget(first.id, floater.data().id, null);
        self.focus_owed = false;
    }

    /// Esc and a press beside the dialog are Cancel. One on the title bar is
    /// neither: a second click on the X leaves the question where it is.
    fn takeEvents(self: *Question, inside: dvui.Rect.Physical) void {
        const bar_bottom = title_bar.height * dvui.windowNaturalScale();
        for (dvui.events()) |*event| {
            if (event.handled) continue;
            const cancels = switch (event.evt) {
                .key => |key| key.action == .down and key.code == .escape,
                .mouse => |mouse| mouse.action == .press and mouse.p.y >= bar_bottom and !inside.contains(mouse.p),
                else => false,
            };
            if (!cancels) continue;
            event.handled = true;
            self.answer = .cancel;
        }
    }

    fn drawWords(self: *const Question) void {
        const theme = ds.tokens.current;
        var buffer: [320]u8 = undefined;
        theme_dvui.words(@src(), headline(&self.why, &buffer), .{
            .font = ds.fontMedium(theme.font_size_lg),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        const reason = if (self.why.isSet()) self.why.reason() else "Its file could not be written.";
        theme_dvui.words(@src(), std.fmt.bufPrint(&buffer, "{s}{s}", .{ if (self.tries > 0) "Still not saved. " else "", reason }) catch reason, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        theme_dvui.words(@src(), "Without saving, what changed since the last save is lost.", .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
        });
    }

    fn drawButtons(self: *Question) void {
        const theme = ds.tokens.current;
        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = 0, .h = layout.snap(theme.space_xs) } });
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .gravity_x = 1 });
        defer row.deinit();
        if (ds.button(@src(), "Close without saving").tag(close_tag).variant(.ghost).draw()) self.answer = .close_anyway;
        if (ds.button(@src(), "Cancel").tag(cancel_tag).variant(.outlined).draw()) self.answer = .cancel;
        if (ds.button(@src(), "Try again").tag(try_tag).variant(.filled).draw()) self.answer = .try_again;
    }
};

test {
    _ = @import("closing_question_tests.zig");
}
