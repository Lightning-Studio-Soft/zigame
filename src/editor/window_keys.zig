//! **The `.window` rows of the shortcut table, claimed at the top of the
//! frame** (`shortcuts.zig`, rule 3).
//!
//! Every other editor key is the preview's, and the preview only listens while
//! the pointer is over the picture and no text field has focus. That is right
//! for `W` and `Ctrl+Z`, which a text field uses; it is wrong for `Ctrl+P`
//! (play), `Ctrl+K` (type a command), ``Ctrl+` `` (the log) and `Ctrl+1…9` /
//! `Ctrl+Shift+1…9` (the saved camera views), which a person reaches for with
//! the pointer over the chat and the composer focused — the exact moment the
//! preview is not listening.
//!
//! So these are taken here, **before any widget draws**. Taking them later is
//! not possible: a focused `TextEntryWidget` marks every key event it is handed
//! as handled, including the ones it does nothing with ("Mark all remaining
//! key events as handled", dvui `TextEntryWidget.processEvent`). Taking them
//! first is only safe because of the other half of rule 3 — a `.window` chord
//! is never one a text field uses (`window_keys_tests.zig` checks every chord
//! against dvui's live keybind table), so the field loses nothing.
//!
//! The shell calls `claim` right after it opens the window frame; a test
//! fixture that draws both panes calls it in the same place.
const std = @import("std");
const dvui = @import("dvui");
const shortcuts = @import("shortcuts.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;
const PreviewPane = @import("preview_pane.zig").PreviewPane;
const Context = @import("context.zig").Context;
const time_controls = @import("../ops/time_controls.zig");
const keyboard_focus = @import("keyboard_focus.zig");

/// Run every `.window` chord in this frame's events, before either pane draws.
/// `owner` is the widget the claimed events are marked handled by (the
/// window frame).
pub fn claim(ctx: *const Context, chat: *ChatPane, preview: *PreviewPane, owner: *const dvui.WidgetData) void {
    // Events exist in the settle pass only (dvui clears them in `end()`).
    if (!ctx.settle_pass) return;
    // A sheet that closed with the keyboard in it left the keyboard in a
    // subwindow nobody draws; the base window takes it back before anything
    // reads a key (`keyboard_focus.recover`).
    keyboard_focus.recover();
    // ⚠ **A rebind in progress wants the next key, whatever it is.** `/input`
    // (and Settings → Input) is "press the thing", and `Ctrl+P` is a key a
    // person may well be binding.
    if (preview.input.listening != null) return;
    // ⚠ **Collect, then run.** `Ctrl+K` ADDS an event (the `/` it types), and
    // appending to dvui's event list while walking it can move the list under
    // the loop: the `handle` below would then mark a stale copy.
    var pending: [max_per_frame]Pending = undefined;
    var count: usize = 0;
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        // Down only: a held chord's auto-repeat must not flip Play and Pause
        // back and forth.
        if (key.action != .down) continue;
        const action = shortcuts.lookupWindow(key.code, key.mod) orelse continue;
        event.handle(@src(), owner);
        if (count < pending.len) {
            // A `.digits` row's argument is the digit pressed.
            pending[count] = .{ .action = action, .slot = shortcuts.digitSlot(key.code) orelse 0, .event_num = event.num };
            count += 1;
        }
    }
    for (pending[0..count]) |claimed| run(claimed, chat, preview);
}

/// One claimed chord, with the slot a `.digits` row carries (0 for the rest)
/// and the event's number (the panel keys hand the later keys of the frame to
/// the panel they move to).
const Pending = struct { action: shortcuts.Action, slot: u8, event_num: u16 };

/// More window chords than anyone presses in one frame; the rest are dropped
/// (their events are still claimed, so they reach no text field either).
const max_per_frame = 8;

fn run(claimed: Pending, chat: *ChatPane, preview: *PreviewPane) void {
    switch (claimed.action) {
        .play_pause => preview.togglePlay(),
        .stop_play => preview.stopPlay(),
        .step_frame => preview.stepFrame(),
        .slower => preview.setSpeed(time_controls.slower(preview.scene.session.time_scale)),
        .faster => preview.setSpeed(time_controls.faster(preview.scene.session.time_scale)),
        .play_from_here => preview.playFromHere(),
        .restart_checkpoint => preview.restartFromCheckpoint(),
        .toggle_logs => preview.toggleLogs(),
        .command_line => _ = chat.openCommandLine(),
        .agent_picker => chat.toggleAgentPicker(null),
        .recall_camera => if (claimed.slot != 0) preview.recallBookmark(claimed.slot),
        .save_camera => if (claimed.slot != 0) preview.saveBookmark(claimed.slot),
        .next_panel => keyboard_focus.cycle(.next, claimed.event_num),
        .previous_panel => keyboard_focus.cycle(.previous, claimed.event_num),
        .toggle_photo_mode => preview.togglePhotoMode(),
        .toggle_settings => preview.toggleSettings(),
        .photo_capture => preview.photoCapture(),
        .toggle_perf_overlay => preview.perf_overlay.toggle(),
        .show_shortcuts => preview.toggleShortcuts(),
        .save_scene => preview.saveScene(),
        .toggle_record => preview.toggleRecord(),
        .snapshot => preview.openSnapshotField(),
        // Every other action is a `.preview` row, which `lookupWindow` never
        // answers (`shortcuts_tests.zig` keeps the two lists apart).
        else => {},
    }
}

test {
    _ = @import("window_keys_tests.zig");
}
