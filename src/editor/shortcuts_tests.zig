//! The `.window` rows of the one shortcut table (`shortcuts.zig`, rule 3):
//! the chords that work from anywhere in the window, text field or not.
//!
//! What the pane harness proves end to end — the chord reaching the preview
//! from over the chat with the composer focused, and the composer keeping its
//! own text — is `window_keys_tests.zig`. This file is the table itself.
const std = @import("std");
const dvui = @import("dvui");
const shortcuts = @import("shortcuts.zig");

const Action = shortcuts.Action;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The platform's primary modifier (Cmd on macOS, Ctrl elsewhere), which the
/// editor's chords take, and Ctrl itself, which the chords on ` and F5 and
/// saving a camera view keep on a Mac (`shortcuts.keepsControl`).
const ctrl: dvui.enums.Mod = @import("shortcuts.zig").primary_mod;
const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(ctrl) | @backingInt(dvui.enums.Mod.lshift)));
const control: dvui.enums.Mod = .lcontrol;
const control_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(dvui.enums.Mod.lcontrol) | @backingInt(dvui.enums.Mod.lshift)));

test "Ctrl+P plays, Ctrl+Shift+P stops, Ctrl+K types a command, Ctrl+` opens the log" {
    try expectEqual(Action.play_pause, shortcuts.lookupWindow(.p, ctrl).?);
    try expectEqual(Action.stop_play, shortcuts.lookupWindow(.p, ctrl_shift).?);
    try expectEqual(Action.command_line, shortcuts.lookupWindow(.k, ctrl).?);
    try expectEqual(Action.toggle_logs, shortcuts.lookupWindow(.grave, control).?);
    // The right-hand Ctrl is the same Ctrl.
    try expectEqual(Action.play_pause, shortcuts.lookupWindow(.p, if (shortcuts.primary_is_command) .rcommand else .rcontrol).?);
    // Exact, like every chord: a bare P is nothing, and neither is Alt+P.
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.p, .none));
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.p, .lalt));
}

test "a window chord is answered by one lookup and never by the other" {
    // `window_keys.claim` takes these at the top of the frame; if the
    // preview's end-of-frame `lookup` answered them too, a chord whose event
    // was somehow left unhandled would run twice.
    try expectEqual(@as(?Action, null), shortcuts.lookup(.p, ctrl));
    try expectEqual(@as(?Action, null), shortcuts.lookup(.p, ctrl_shift));
    try expectEqual(@as(?Action, null), shortcuts.lookup(.k, ctrl));
    try expectEqual(@as(?Action, null), shortcuts.lookup(.grave, control));
    // …and the preview's own keys stay the preview's.
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.z, ctrl));
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.w, .none));
    try expectEqual(Action.undo, shortcuts.lookup(.z, ctrl).?);
}

test "the key marked delete on a Mac, which sends Backspace, deletes the selection there and nowhere else" {
    try expectEqual(dvui.enums.Key.delete, shortcuts.asMarked(.backspace, true));
    try expectEqual(dvui.enums.Key.backspace, shortcuts.asMarked(.backspace, false));
    try expectEqual(dvui.enums.Key.w, shortcuts.asMarked(.w, true));
    try expectEqual(Action.delete, shortcuts.lookup(.delete, .none).?);
    try expectEqual(@as(?Action, if (shortcuts.primary_is_command) .delete else null), shortcuts.lookup(.backspace, .none));
    // Held with Cmd or Ctrl it is nobody's, like Delete.
    try expectEqual(@as(?Action, null), shortcuts.lookup(.backspace, ctrl));
}

test "every window row is a chord that holds Ctrl, or a function key" {
    // Half of what makes rule 3 safe: a bare letter could never be a window
    // row, because a focused field types it; a function key it never does
    // (`F6`, the panel key). (The other half — no dvui text-entry keybind
    // among them — needs a live `dvui.Window`, so it is `window_keys_tests.zig`.)
    var rows: usize = 0;
    for (shortcuts.table) |entry| {
        if (entry.scope != .window) continue;
        rows += 1;
        try expect(entry.action != null);
        switch (entry.binding) {
            .chord => |chord| try expect(chord.ctrl or isFunctionKey(chord.key)),
            .digits => |mods| try expect(mods.ctrl),
            .gesture => return error.WindowRowIsAGesture,
        }
    }
    try expect(rows >= 8);
}

fn isFunctionKey(key: dvui.enums.Key) bool {
    return switch (key) {
        .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => true,
        else => false,
    };
}

test "photo mode is F11, and Cmd+F11 where a bare F11 is the system's" {
    // macOS keeps F11 for Show Desktop, so a bare F11 never reaches the app:
    // there the chord takes the primary modifier, and a bare F11 is nothing of
    // ours. Everywhere else it is the bare key, and Ctrl+F11 is nothing.
    const shift: dvui.enums.Mod = .lshift;
    if (shortcuts.f11_is_the_systems) {
        try expectEqual(Action.toggle_photo_mode, shortcuts.lookupWindow(.f11, ctrl).?);
        try expectEqual(Action.photo_capture, shortcuts.lookupWindow(.f11, ctrl_shift).?);
        try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.f11, .none));
        try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.f11, shift));
    } else {
        try expectEqual(Action.toggle_photo_mode, shortcuts.lookupWindow(.f11, .none).?);
        try expectEqual(Action.photo_capture, shortcuts.lookupWindow(.f11, shift).?);
        try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.f11, ctrl));
    }
    var buffer: [32]u8 = undefined;
    try expectEqualStrings(shortcuts.photo_mode_key, shortcuts.chordText(&buffer, .toggle_photo_mode));
    try expectEqualStrings(shortcuts.photo_capture_key, shortcuts.chordText(&buffer, .photo_capture));
}

test "F6 and Shift+F6 move the keyboard between panels, from anywhere" {
    try expectEqual(Action.next_panel, shortcuts.lookupWindow(.f6, .none).?);
    try expectEqual(Action.previous_panel, shortcuts.lookupWindow(.f6, .lshift).?);
    try expectEqual(@as(?Action, null), shortcuts.lookup(.f6, .none));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Shift+F6", shortcuts.chordText(&buffer, .previous_panel));
}

test "Ctrl+1..9 recalls a camera view and Ctrl+Shift+1..9 saves one, top row or keypad" {
    try expectEqual(Action.recall_camera, shortcuts.lookupWindow(.three, ctrl).?);
    try expectEqual(Action.recall_camera, shortcuts.lookupWindow(.kp_9, ctrl).?);
    try expectEqual(Action.save_camera, shortcuts.lookupWindow(.one, control_shift).?);
    // On a Mac, Cmd+Shift+3/4/5 are the system's screenshots, so saving stays
    // on Ctrl+Shift there and Cmd+Shift+digit is nothing of ours.
    if (shortcuts.primary_is_command) try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.three, ctrl_shift));
    try expectEqual(@as(u8, 3), shortcuts.digitSlot(.three).?);
    try expectEqual(@as(u8, 9), shortcuts.digitSlot(.kp_9).?);
    try expectEqual(@as(u8, 1), shortcuts.digitSlot(.kp_1).?);
    // 0 is not a slot, and a bare digit is nothing (it is typed, in a field).
    try expectEqual(@as(?u8, null), shortcuts.digitSlot(.zero));
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.zero, ctrl));
    try expectEqual(@as(?Action, null), shortcuts.lookupWindow(.three, .none));
    try expectEqual(@as(?Action, null), shortcuts.lookup(.three, ctrl));
    // One line in the F1 sheet for nine keys.
    var buffer: [32]u8 = undefined;
    try expectEqualStrings(shortcuts.primary_name ++ "+1…9", shortcuts.bindingText(&buffer, .{ .digits = .{ .ctrl = true } }));
    try expectEqualStrings("Ctrl+Shift+1…9", shortcuts.bindingText(&buffer, .{ .digits = .{ .ctrl = true, .shift = true } }));
}

test "the tooltips and the F1 sheet print the window chords the way a keyboard reads" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings(shortcuts.primary_name ++ "+P", shortcuts.chordText(&buffer, .play_pause));
    try expectEqualStrings(shortcuts.primary_name ++ "+Shift+P", shortcuts.chordText(&buffer, .stop_play));
    try expectEqualStrings(shortcuts.primary_name ++ "+K", shortcuts.chordText(&buffer, .command_line));
    try expectEqualStrings(shortcuts.primary_name ++ "+Shift+M", shortcuts.chordText(&buffer, .agent_picker));
    try expectEqualStrings("Ctrl+`", shortcuts.chordText(&buffer, .toggle_logs));
    try expectEqualStrings(shortcuts.primary_name ++ "+,", shortcuts.chordText(&buffer, .toggle_settings));
}
