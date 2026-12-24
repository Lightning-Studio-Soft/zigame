//! **One table of every editor shortcut**, read by both the key handler
//! (`editor/preview_pane.zig`'s `processInput`) and the F1 sheet that lists
//! them, so the help can never drift from the bindings — the classic failure
//! where a key is rebound and the documentation quietly lies.
//!
//! Four rules the table encodes:
//!
//! 1. **A binding is either a key chord or a pointer gesture.** Gestures
//!    (`Alt + drag`, `Ctrl + drag`) have no key to press, but a person looking
//!    for "how do I orbit" needs them in the same list, so they are rows here
//!    with a written-out binding instead of a chord.
//! 2. **A `.preview` row never fires while a text field has focus.** `lookup`
//!    is only called behind the preview's existing "owns the keyboard" gate
//!    (pointer over the pane or a drag under way, AND
//!    `Context.text_input_active` false), which is what keeps `Ctrl+Z` undoing
//!    text in the composer rather than reverting the scene.
//! 3. **A `.window` row fires anywhere, focus or not — and may only be a chord
//!    no text field uses.** `Ctrl+P`, `Ctrl+K`, ``Ctrl+` `` and the camera
//!    digits are useful with the pointer over the chat and the composer
//!    focused, so `window_keys.claim` takes them at the TOP of the frame,
//!    before any widget draws (a focused `TextEntryWidget` marks every key it
//!    is handed as handled, so a later handler would never see them). What
//!    keeps that safe is the second half of the rule: every window chord holds
//!    Ctrl — or is a function key, which no text field types (`F6`, the panel
//!    key) — and none of them is one of dvui's text-entry keybinds
//!    (`window_keys_tests.zig` checks the live keybind table), so a focused
//!    field never loses a key it would have used.
//! 4. **A chord matches exactly.** `Ctrl+Z` does not fire on `Ctrl+Shift+Z`:
//!    they are two different rows with two different actions.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const list_find = @import("list_find.zig");

/// **What a chord's `ctrl` means here: the platform's primary modifier.** Cmd
/// on macOS — every Mac app has it, and so do dvui's own text fields — and
/// Ctrl elsewhere.
/// The editor's gestures take it too: Ctrl+click on a Mac is a right
/// click. Two chords stay on Ctrl on a Mac because macOS keeps their Cmd form
/// for itself (`keepsControl`).
pub const primary_is_command = builtin.os.tag.isDarwin();

/// The primary modifier as dvui spells it, for whoever presses one (a test,
/// a synthesized event): left Cmd on macOS, left Ctrl elsewhere.
pub const primary_mod: dvui.enums.Mod = if (primary_is_command) .lcommand else .lcontrol;

/// The primary modifier's name in a label: `Cmd` or `Ctrl`.
pub const primary_name = if (primary_is_command) "Cmd" else "Ctrl";

/// Alt's name in a label: macOS calls it Option.
const alt_name = if (primary_is_command) "Option" else "Alt";

/// Whether a chord on `key` (with Shift or not) keeps Ctrl even where the
/// primary modifier is Cmd, because macOS takes its Cmd form for itself:
/// Cmd+` cycles an app's windows, Cmd+F5 turns VoiceOver on, and Cmd+Shift+3,
/// 4 and 5 take screenshots — so saving a camera view stays Ctrl+Shift+1…9 on
/// a Mac while going to one is Cmd+1…9.
pub fn keepsControl(key: dvui.enums.Key, shift: bool) bool {
    if (!primary_is_command) return false;
    // Cmd+Tab is the app switcher: the views' Ctrl+Tab stays Ctrl.
    if (key == .grave or key == .f5 or key == .tab) return true;
    return shift and digitSlot(key) != null;
}

/// Whether the primary modifier (Cmd on macOS, Ctrl elsewhere) is held.
/// **A bare F11 never reaches a Mac app**: it is the system's Show Desktop key
/// (on by default; measured on macOS 26.6, where no hotkey was customised), so
/// photo mode and its capture take the primary modifier there — Cmd+F11 and
/// Cmd+Shift+F11 — and stay F11 and Shift+F11 everywhere else.
pub const f11_is_the_systems = primary_is_command;

/// How the photo-mode key reads on this platform, for a notice.
pub const photo_mode_key = (if (f11_is_the_systems) primary_name ++ "+" else "") ++ "F11";
/// …and its capture.
pub const photo_capture_key = (if (f11_is_the_systems) primary_name ++ "+" else "") ++ "Shift+F11";

pub fn primaryHeld(mod: dvui.enums.Mod) bool {
    return if (primary_is_command) mod.command() else mod.control();
}

/// Whether a modifier that makes a key a chord rather than typing is held:
/// Ctrl, Cmd or Alt.
pub fn chordModHeld(mod: dvui.enums.Mod) bool {
    return mod.control() or mod.command() or mod.alt();
}

/// For a chord on `key`: whether its own modifier is held, and whether the
/// other one is (on a Mac, a Cmd chord does not fire with Ctrl also down, nor
/// a Ctrl one with Cmd). Elsewhere Cmd (the Super key) is ignored, as before.
fn chordModifier(key: dvui.enums.Key, shift: bool, mod: dvui.enums.Mod) struct { held: bool, other: bool } {
    if (!primary_is_command) return .{ .held = mod.control(), .other = false };
    if (keepsControl(key, shift)) return .{ .held = mod.control(), .other = mod.command() };
    return .{ .held = mod.command(), .other = mod.control() };
}

/// What a shortcut does. The handler switches over this exhaustively, so a new
/// row in the table is a compile error until it is wired.
pub const Action = enum {
    gizmo_translate,
    gizmo_rotate,
    gizmo_scale,
    gizmo_none,
    toggle_space,
    toggle_drawer,
    frame_selection,
    frame_scene,
    drop_to_surface,
    select_all,
    duplicate,
    delete,
    add_entity,
    save_scene,
    undo,
    redo,
    show_shortcuts,
    /// Start or stop recording a `.replay` of the play session.
    toggle_record,
    /// Snapshot the live world to `snapshots/<name>.json`.
    snapshot,
    /// Show or hide the perf overlay over the picture.
    toggle_perf_overlay,
    /// Play when stopped or paused, pause when playing — the tool bar's
    /// Play and Pause chips on one key (`.window` scope).
    play_pause,
    /// Stop and restore the world (`.window` scope).
    stop_play,
    /// One fixed frame, pausing first (`.window` scope).
    step_frame,
    /// The next slower speed: 4x, 2x, 1x, 0.5x, 0.25x (`.window` scope).
    slower,
    /// The next faster speed (`.window` scope).
    faster,
    /// Settings opened or closed (`.window` scope; the title bar's gear).
    toggle_settings,
    /// Play with the game's camera starting at the editor's view (`.window`).
    play_from_here,
    /// Stop, load the open scene as the last checkpoint has it, Play
    /// (`.window` scope).
    restart_checkpoint,
    /// Put the keyboard in the chat composer with `/` typed, which opens the
    /// command completion (`.window` scope).
    command_line,
    /// Open or close the log drawer under the picture (`.window` scope).
    toggle_logs,
    /// Jump the editor camera to saved view N — the digit pressed
    /// (`.window` scope, a `.digits` row).
    recall_camera,
    /// Save the view on screen as saved view N (`.window` scope).
    save_camera,
    /// **Move the keyboard to the next panel** — the chat and tool bar, the
    /// inspect drawer, an open sheet — landing where it last was in it
    /// (`.window` scope; `keyboard_focus.cycle`).
    /// Inside a panel, Tab walks it.
    next_panel,
    /// The same, backwards.
    previous_panel,
    /// **Photo mode** (docs/RENDERING.md → "Capture"): the picture alone —
    /// no chat, no title bar, no tool bar, no status strip — and back
    /// (`.window` scope).
    toggle_photo_mode,
    /// A full-resolution still of the picture through the `capture` op
    /// (3840x2160 into `.zigame/captures/`), from anywhere (`.window` scope).
    photo_capture,
    /// **Lane views**, only while lanes exist:
    /// focus the main view.
    view_main,
    /// Focus lane N's view — the digit pressed (a `.digits` row).
    view_lane,
    /// Focus the next view, or the one before.
    view_next,
    view_previous,
    /// Maximise the focused view, or put the grid back.
    view_maximise,
    /// **The agent and model picker** under the title bar's agent caption
    /// (`chat_model_picker.zig`), from anywhere (`.window` scope).
    agent_picker,
};

/// **Where a row is live.** See rules 2 and 3 in the file comment.
pub const Scope = enum {
    /// Only while the preview owns the keyboard: the pointer is over the
    /// picture (or a look-drag is on) and no text field has focus.
    preview,
    /// Anywhere in the window, even with a text field focused — claimed at the
    /// top of the frame by `window_keys.claim`. Only for chords no text field
    /// binds (asserted against dvui's own keybind table).
    window,
};

/// A key plus the modifiers that must be held — and, implicitly, the ones that
/// must not be: a chord with `ctrl = false` does not fire while Ctrl is down.
pub const Chord = struct {
    key: dvui.enums.Key,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn matches(self: Chord, key: dvui.enums.Key, mod: dvui.enums.Mod) bool {
        const modifier = chordModifier(self.key, self.shift, mod);
        return self.key == key and
            self.ctrl == modifier.held and !modifier.other and
            self.shift == mod.shift() and
            self.alt == mod.alt();
    }

    pub fn eql(self: Chord, other: Chord) bool {
        return self.key == other.key and self.ctrl == other.ctrl and self.shift == other.shift and self.alt == other.alt;
    }
};

/// The modifiers of a `.digits` row — a chord without its key.
pub const Mods = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn matches(self: Mods, mod: dvui.enums.Mod) bool {
        // A digit row with Shift (saving a view) keeps Ctrl on a Mac.
        const modifier = chordModifier(.one, self.shift, mod);
        return self.ctrl == modifier.held and !modifier.other and self.shift == mod.shift() and self.alt == mod.alt();
    }

    /// These modifiers on one key.
    pub fn on(self: Mods, key: dvui.enums.Key) Chord {
        return .{ .key = key, .ctrl = self.ctrl, .shift = self.shift, .alt = self.alt };
    }
};

/// How a shortcut is invoked.
pub const Binding = union(enum) {
    /// A key chord the handler matches.
    chord: Chord,
    /// **Nine chords in one row**: these modifiers with any digit 1 … 9, on the
    /// top row or the keypad; the digit is the argument (`digitSlot`). The
    /// camera views are one action with a number, not nine actions, and the
    /// F1 sheet lists them as one line.
    digits: Mods,
    /// A pointer gesture, written out ("Alt + drag"). Listed, never matched.
    gesture: []const u8,
};

/// The digit keys a `.digits` row answers: 1 … 9, then the keypad's.
pub const digit_keys = [_]dvui.enums.Key{ .one, .two, .three, .four, .five, .six, .seven, .eight, .nine, .kp_1, .kp_2, .kp_3, .kp_4, .kp_5, .kp_6, .kp_7, .kp_8, .kp_9 };

/// `.three` → 3, `.kp_7` → 7; null for any other key (0 is not a slot).
pub fn digitSlot(key: dvui.enums.Key) ?u8 {
    for (digit_keys, 0..) |candidate, index| {
        if (candidate == key) return @intCast(index % 9 + 1);
    }
    return null;
}

/// Every concrete chord a binding answers — one for a `.chord`, eighteen for
/// a `.digits` row, none for a gesture. What the "no chord twice" guard and
/// the text-field keybind check walk.
pub fn chordsOf(binding: Binding, out: *[digit_keys.len]Chord) []const Chord {
    switch (binding) {
        .chord => |chord| {
            out[0] = chord;
            return out[0..1];
        },
        .digits => |mods| {
            for (digit_keys, 0..) |key, index| out[index] = mods.on(key);
            return out[0..digit_keys.len];
        },
        .gesture => return out[0..0],
    }
}

/// The heading a row appears under in the F1 sheet.
pub const Group = enum {
    selection,
    gizmo,
    camera,
    scene,
    history,
    play,
    testing,
    panes,
    screens,
    views,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .selection => "Selecting",
            .gizmo => "Moving things",
            .camera => "The camera",
            .scene => "The scene",
            .history => "Undo",
            .play => "Playing (anywhere in the window)",
            .testing => "Testing and recording",
            .panes => "Panes and help",
            .screens => "Game screens",
            .views => "Lane views (while lanes exist)",
        };
    }
};

/// One row.
pub const Entry = struct {
    /// Null for a gesture row: there is no action to dispatch, only something
    /// to tell the reader about.
    action: ?Action,
    binding: Binding,
    /// What it does, in the words the F1 sheet shows. Never empty (asserted).
    description: []const u8,
    group: Group,
    /// Where the row is live (rules 2 and 3 above).
    scope: Scope = .preview,
};

/// **The** table. Every key the editor's 3D view responds to is here, and the
/// handler reaches it only through `lookup`.
pub const table = [_]Entry{
    // Selecting
    .{ .action = null, .binding = .{ .gesture = "Click" }, .description = "Select what is under the pointer", .group = .selection },
    .{ .action = null, .binding = .{ .gesture = "Double click" }, .description = "Select and open the drawer", .group = .selection },
    .{ .action = null, .binding = .{ .gesture = "Shift + click" }, .description = "Add to the selection", .group = .selection },
    .{ .action = null, .binding = .{ .gesture = primary_name ++ " + click" }, .description = "Add to or remove from the selection", .group = .selection },
    .{ .action = null, .binding = .{ .gesture = primary_name ++ " + drag on empty space" }, .description = "Box-select what is inside", .group = .selection },
    .{ .action = .select_all, .binding = .{ .chord = .{ .key = .a, .ctrl = true } }, .description = "Select every visible object", .group = .selection },
    .{ .action = null, .binding = .{ .gesture = "Esc" }, .description = "Close the drawer, then deselect", .group = .selection },

    // Moving things
    .{ .action = .gizmo_translate, .binding = .{ .chord = .{ .key = .w } }, .description = "Move handles", .group = .gizmo },
    .{ .action = .gizmo_rotate, .binding = .{ .chord = .{ .key = .e } }, .description = "Rotate handles", .group = .gizmo },
    .{ .action = .gizmo_scale, .binding = .{ .chord = .{ .key = .r } }, .description = "Scale handles", .group = .gizmo },
    .{ .action = .gizmo_none, .binding = .{ .chord = .{ .key = .q } }, .description = "Hide the handles", .group = .gizmo },
    .{ .action = .toggle_space, .binding = .{ .chord = .{ .key = .x } }, .description = "World axes / the object's own", .group = .gizmo },
    .{ .action = null, .binding = .{ .gesture = primary_name ++ " (held while dragging)" }, .description = "Snap: grid, 15°, tenths", .group = .gizmo },
    .{ .action = null, .binding = .{ .gesture = "Esc (during a drag)" }, .description = "Cancel the drag, put it back", .group = .gizmo },

    // The camera
    .{ .action = null, .binding = .{ .gesture = "Right-drag" }, .description = "Look; W A S D E Q fly", .group = .camera },
    .{ .action = null, .binding = .{ .gesture = alt_name ++ " + drag" }, .description = "Orbit the selection", .group = .camera },
    .{ .action = null, .binding = .{ .gesture = "Middle-drag" }, .description = "Pan the view", .group = .camera },
    .{ .action = null, .binding = .{ .gesture = "Wheel" }, .description = "Zoom; fly speed while looking", .group = .camera },
    .{ .action = .frame_selection, .binding = .{ .chord = .{ .key = .f } }, .description = "Frame the selection", .group = .camera },
    .{ .action = .frame_scene, .binding = .{ .chord = .{ .key = .home } }, .description = "Frame the whole scene", .group = .camera },
    .{ .action = .recall_camera, .binding = .{ .digits = .{ .ctrl = true } }, .description = "Go to saved view 1-9 (from anywhere)", .group = .camera, .scope = .window },
    .{ .action = .save_camera, .binding = .{ .digits = .{ .ctrl = true, .shift = true } }, .description = "Save this view as 1-9 (from anywhere)", .group = .camera, .scope = .window },
    .{ .action = null, .binding = .{ .gesture = "/camera" }, .description = "Saved views: go to, rename, save over, delete", .group = .camera },

    // The scene
    .{ .action = .duplicate, .binding = .{ .chord = .{ .key = .d, .ctrl = true } }, .description = "Duplicate the selection", .group = .scene },
    .{ .action = .delete, .binding = .{ .chord = .{ .key = .delete } }, .description = "Delete the selection", .group = .scene },
    .{ .action = .drop_to_surface, .binding = .{ .chord = .{ .key = .end } }, .description = "Drop onto what is below", .group = .scene },
    .{ .action = .add_entity, .binding = .{ .chord = .{ .key = .a, .ctrl = true, .shift = true } }, .description = "Open the add palette", .group = .scene },
    .{ .action = .save_scene, .binding = .{ .chord = .{ .key = .s, .ctrl = true } }, .description = "Save the open scene", .group = .scene, .scope = .window },
    // Phase 9: bringing a file in is a GESTURE, not a key — the sheet says so
    // rather than leaving a person to discover it (docs/ASSETS.md).
    .{ .action = null, .binding = .{ .gesture = "Drop a file" }, .description = "Import a picture, model, sound, font or sky where you drop it", .group = .scene },
    .{ .action = null, .binding = .{ .gesture = "/scenes" }, .description = "Open, load under, start, new, duplicate or rename a scene", .group = .scene },
    .{ .action = null, .binding = .{ .gesture = "/publish" }, .description = "Build a release and upload it to itch.io", .group = .scene },

    // Undo
    .{ .action = .undo, .binding = .{ .chord = .{ .key = .z, .ctrl = true } }, .description = "Undo the last checkpoint", .group = .history },
    .{ .action = .redo, .binding = .{ .chord = .{ .key = .y, .ctrl = true } }, .description = "Redo the last undo", .group = .history },
    .{ .action = .redo, .binding = .{ .chord = .{ .key = .z, .ctrl = true, .shift = true } }, .description = "Redo the last undo", .group = .history },

    // Playing — `.window` rows: they work with the pointer over the chat and
    // the composer focused, because no text field uses these chords.
    .{ .action = .play_pause, .binding = .{ .chord = .{ .key = .p, .ctrl = true } }, .description = "Play, or pause what is playing", .group = .play, .scope = .window },
    .{ .action = .stop_play, .binding = .{ .chord = .{ .key = .p, .ctrl = true, .shift = true } }, .description = "Stop and put the world back", .group = .play, .scope = .window },
    // Time controls: a frame-advance on the
    // key video players use for one, the speeds on its shifted neighbours
    // (Shift+, and Shift+. are < and >), and the F5 family for the two ways to
    // start over.
    .{ .action = .step_frame, .binding = .{ .chord = .{ .key = .period, .ctrl = true } }, .description = "Step one frame (pauses first)", .group = .play, .scope = .window },
    .{ .action = .slower, .binding = .{ .chord = .{ .key = .comma, .ctrl = true, .shift = true } }, .description = "Slower: 4x, 2x, 1x, 0.5x, 0.25x", .group = .play, .scope = .window },
    .{ .action = .faster, .binding = .{ .chord = .{ .key = .period, .ctrl = true, .shift = true } }, .description = "Faster", .group = .play, .scope = .window },
    .{ .action = .play_from_here, .binding = .{ .chord = .{ .key = .f5, .ctrl = true } }, .description = "Play from here: the game camera starts at this view", .group = .play, .scope = .window },
    .{ .action = .restart_checkpoint, .binding = .{ .chord = .{ .key = .f5, .ctrl = true, .shift = true } }, .description = "Restart from the last checkpoint", .group = .play, .scope = .window },

    // Testing and recording (docs/TESTING.md → "In the editor"). `.window`
    // rows, like save and F1: no text field uses them, so they work wherever
    // the pointer is. (The add palette's Ctrl+Shift+A stays the picture's:
    // dvui reads it as a text field's select-all.)
    .{ .action = .toggle_record, .binding = .{ .chord = .{ .key = .r, .ctrl = true, .shift = true } }, .description = "Record a video of play, or stop it", .group = .testing, .scope = .window },
    .{ .action = .snapshot, .binding = .{ .chord = .{ .key = .s, .ctrl = true, .shift = true } }, .description = "Snapshot the live world", .group = .testing, .scope = .window },
    .{ .action = .toggle_perf_overlay, .binding = .{ .chord = .{ .key = .f3 } }, .description = "Frame time by system, against the budget", .group = .testing, .scope = .window },

    // Panes and help
    .{ .action = .toggle_drawer, .binding = .{ .chord = .{ .key = .i } }, .description = "Open or close the inspect drawer", .group = .panes },
    .{ .action = .command_line, .binding = .{ .chord = .{ .key = .k, .ctrl = true } }, .description = "Type a / command in the chat (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = .toggle_logs, .binding = .{ .chord = .{ .key = .grave, .ctrl = true } }, .description = "Open or close the log drawer (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = .agent_picker, .binding = .{ .chord = .{ .key = .m, .ctrl = true, .shift = true } }, .description = "Choose the agent, its model and its reasoning effort (from anywhere)", .group = .panes, .scope = .window },
    // Keyboard-only navigation (Phase 16):
    // Tab, Shift+Tab and the arrows walk the panel the keyboard is in; F6 is
    // the one key that leaves it.
    .{ .action = .toggle_photo_mode, .binding = .{ .chord = .{ .key = .f11, .ctrl = f11_is_the_systems } }, .description = "Photo mode: the picture alone, chrome hidden (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = .photo_capture, .binding = .{ .chord = .{ .key = .f11, .ctrl = f11_is_the_systems, .shift = true } }, .description = "Capture a 4K still of the picture into .zigame/captures (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = .next_panel, .binding = .{ .chord = .{ .key = .f6 } }, .description = "Keyboard to the next panel: chat and tool bar, drawer, sheet (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = .previous_panel, .binding = .{ .chord = .{ .key = .f6, .shift = true } }, .description = "Keyboard to the previous panel (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = null, .binding = .{ .gesture = "Tab / Shift+Tab" }, .description = "Next / previous control in the panel; Enter or Space presses it", .group = .panes },
    .{ .action = null, .binding = .{ .gesture = "/assets" }, .description = "Every file in the project, with where-used counts", .group = .panes },
    .{ .action = null, .binding = .{ .gesture = "/input" }, .description = "Every action, what pushes it, and what it reads right now", .group = .panes },
    .{ .action = .toggle_settings, .binding = .{ .chord = .{ .key = .comma, .ctrl = true } }, .description = "Settings: this computer's and this project's (from anywhere)", .group = .panes, .scope = .window },
    .{ .action = null, .binding = .{ .gesture = "/settings" }, .description = "The same, from the chat", .group = .panes },
    .{ .action = .show_shortcuts, .binding = .{ .chord = .{ .key = .f1 } }, .description = "Show this list", .group = .panes, .scope = .window },
    .{ .action = .show_shortcuts, .binding = .{ .chord = .{ .key = .slash, .shift = true } }, .description = "Show this list", .group = .panes },
    .{ .action = null, .binding = .{ .gesture = "/screens" }, .description = "Edit a menu or HUD; return to the game", .group = .screens },
    .{ .action = null, .binding = .{ .gesture = "/theme" }, .description = "Game fonts, colours and sizes", .group = .screens },
    .{ .action = null, .binding = .{ .gesture = "Drag a widget" }, .description = "Move it; hold " ++ primary_name ++ " to snap to the grid", .group = .screens },
    .{ .action = null, .binding = .{ .gesture = "Bottom-right handle" }, .description = "Resize; R resizes from the widget body", .group = .screens },
    .{ .action = null, .binding = .{ .gesture = alt_name ++ " + anchor click" }, .description = "Choose an anchor without moving the widget", .group = .screens },

    // Lane views: the right pane as the main
    // view and one per lane. Live while the pointer is over any view.
    .{ .action = .view_main, .binding = .{ .chord = .{ .key = .zero, .alt = true } }, .description = "Focus the main view", .group = .views },
    .{ .action = .view_lane, .binding = .{ .digits = .{ .alt = true } }, .description = "Focus lane 1-9's view", .group = .views },
    .{ .action = .view_next, .binding = .{ .chord = .{ .key = .tab, .ctrl = true } }, .description = "Focus the next view", .group = .views },
    .{ .action = .view_previous, .binding = .{ .chord = .{ .key = .tab, .ctrl = true, .shift = true } }, .description = "Focus the previous view", .group = .views },
    .{ .action = .view_maximise, .binding = .{ .chord = .{ .key = .enter, .ctrl = true } }, .description = "Maximise the focused view, or back to the grid", .group = .views },
    .{ .action = null, .binding = .{ .gesture = "Double click a view's name" }, .description = "Maximise it, or back to the grid", .group = .views },
    .{ .action = null, .binding = .{ .gesture = "Esc" }, .description = "Back to the grid", .group = .views },
    .{ .action = null, .binding = .{ .gesture = "Drag in a lane's view" }, .description = "Orbit its own camera; middle-drag pans, the wheel zooms", .group = .views },
};

/// The action bound to this key and modifier set, or null.
///
/// Call it only when the preview owns the keyboard: this function knows nothing
/// about focus, and `Ctrl+Z` must reach a focused text entry unchanged.
/// **Keys the preview has to be given before any widget draws.**
///
/// Every other shortcut is dispatched at the very end of the frame, after each
/// widget has had its chance to claim the event — the ordering rule that lets a
/// number box, a dropdown and the tree keep their own keys. These two do not
/// wait there, because they are the only editor keys dvui itself binds:
/// `Window.keybinds` maps `Home`/`End` to `line_start`/`line_end` and
/// `TextEntryWidget` claims them the moment it has focus, and the preview's
/// gate against that (`Context.text_input_active`) is read from the PREVIOUS
/// frame. Taking them at the top of the frame closes that window.
///
/// The gate is otherwise unchanged: this is still only reached while the
/// preview owns the keyboard, so `Home` in the composer still moves the caret.
///
/// ⚠ It is **not** why they looked dead in the Phase 7 gate run. That was the
/// capture harness: `keybd_event(VK_HOME, bScan = 0, KEYEVENTF_EXTENDEDKEY)`
/// reaches SDL3 as `SDL_SCANCODE_UNKNOWN` — Windows fills the scan code in for
/// a letter and not for these — so dvui was handed `code=unknown` and no
/// binding could ever match. Measured 2026-09-04 by logging every arriving key:
/// with the real scan code (0x47 / 0x4F) passed explicitly the same call
/// arrives as `home` / `end` and both keys work. A synthetic key that does not
/// arrive looks exactly like a key nothing is bound to.
pub const early = [_]Action{ .frame_scene, .drop_to_surface };

/// **The rows that edit what the picture shows** — the selection, the handles
/// and the view of the level: the gizmo modes and space, framing, dropping,
/// selecting all, duplicating and deleting. While a game screen that takes the
/// input is up (`PreviewPane.pictureBelongsToGame`) they do nothing, for the
/// same reason a click on the picture does nothing: the picture is the game's,
/// the handles are hidden, and Delete must not remove a selection nobody can
/// see. Everything else keeps working — the
/// window-wide chords, undo, save, the drawer, F1.
pub fn actsOnThePicture(action: Action) bool {
    return switch (action) {
        .gizmo_translate,
        .gizmo_rotate,
        .gizmo_scale,
        .gizmo_none,
        .toggle_space,
        .frame_selection,
        .frame_scene,
        .drop_to_surface,
        .select_all,
        .duplicate,
        .delete,
        => true,
        else => false,
    };
}

/// The action to run at the START of the frame for this chord, or null when it
/// waits its turn like everything else.
pub fn earlyClaim(key: dvui.enums.Key, mod: dvui.enums.Mod) ?Action {
    const action = lookup(key, mod) orelse return null;
    for (early) |claimed| {
        if (claimed == action) return action;
    }
    return null;
}

/// The `.preview` row bound to this key and modifier set, or null. A
/// `.window` row is never answered here: `window_keys.claim` took it at the
/// top of the frame, and answering it twice would run it twice.
pub fn lookup(key: dvui.enums.Key, mod: dvui.enums.Mod) ?Action {
    return lookupIn(.preview, asMarked(key, primary_is_command), mod);
}

/// The key somebody presses by its mark. The one marked "delete" on a Mac sends
/// Backspace, and its Delete takes fn as well: there the picture takes either.
pub fn asMarked(key: dvui.enums.Key, on_a_mac: bool) dvui.enums.Key {
    return if (on_a_mac and key == .backspace) .delete else key;
}

/// The `.window` row bound to this key and modifier set, or null — what
/// `window_keys.claim` asks before any widget draws.
pub fn lookupWindow(key: dvui.enums.Key, mod: dvui.enums.Mod) ?Action {
    return lookupIn(.window, key, mod);
}

fn lookupIn(scope: Scope, key: dvui.enums.Key, mod: dvui.enums.Mod) ?Action {
    for (table) |entry| {
        if (entry.scope != scope) continue;
        switch (entry.binding) {
            .chord => |chord| if (chord.matches(key, mod)) return entry.action,
            .digits => |mods| if (digitSlot(key) != null and mods.matches(mod)) return entry.action,
            .gesture => {},
        }
    }
    return null;
}

/// The first chord bound to `action`, for a button's tooltip ("Inspect (I)").
pub fn chordFor(action: Action) ?Chord {
    for (table) |entry| {
        const bound = entry.action orelse continue;
        if (bound != action) continue;
        switch (entry.binding) {
            .chord => |chord| return chord,
            .digits, .gesture => {},
        }
    }
    return null;
}

/// `"Ctrl+Shift+Z"` (`"Cmd+Shift+Z"` on macOS), `"F1"`, `"Delete"` — the
/// printed form of a chord.
pub fn writeChord(writer: *std.Io.Writer, chord: Chord) !void {
    if (chord.ctrl) try writer.writeAll(if (keepsControl(chord.key, chord.shift)) "Ctrl+" else primary_name ++ "+");
    if (chord.shift) try writer.writeAll("Shift+");
    if (chord.alt) try writer.writeAll(alt_name ++ "+");
    try writer.writeAll(keyName(chord.key));
}

/// A chord (or gesture) as text, into `buffer`. Never fails: a binding that
/// does not fit is truncated rather than dropped, since this only ever labels
/// a row.
pub fn bindingText(buffer: []u8, binding: Binding) []const u8 {
    switch (binding) {
        .gesture => |text| return text,
        .chord => |chord| {
            var writer = std.Io.Writer.fixed(buffer);
            writeChord(&writer, chord) catch {};
            return writer.buffered();
        },
        .digits => |mods| {
            var writer = std.Io.Writer.fixed(buffer);
            if (mods.ctrl) writer.writeAll(if (keepsControl(.one, mods.shift)) "Ctrl+" else primary_name ++ "+") catch {};
            if (mods.shift) writer.writeAll("Shift+") catch {};
            if (mods.alt) writer.writeAll(alt_name ++ "+") catch {};
            writer.writeAll("1…9") catch {};
            return writer.buffered();
        },
    }
}

/// Whether the F1 sheet's search leaves this row: by its key ("ctrl+d"), what it
/// does, or its heading.
pub fn isFound(query: []const u8, entry: *const Entry) bool {
    var buffer: [40]u8 = undefined;
    const texts = [_][]const u8{ bindingText(&buffer, entry.binding), entry.description, entry.group.title() };
    return list_find.foundIn(query, &.{&texts});
}

/// `chordFor(action)` printed into `buffer`, or "" when the action has no key.
pub fn chordText(buffer: []u8, action: Action) []const u8 {
    const chord = chordFor(action) orelse return "";
    return bindingText(buffer, .{ .chord = chord });
}

/// How a key is written on a keyboard. Only the keys the table uses need a
/// name; anything else falls back to its enum tag, which is close enough for a
/// key nobody has bound yet.
fn keyName(key: dvui.enums.Key) []const u8 {
    return switch (key) {
        .a => "A",
        .d => "D",
        .e => "E",
        .f => "F",
        .i => "I",
        .k => "K",
        .m => "M",
        .p => "P",
        .q => "Q",
        .r => "R",
        .s => "S",
        .w => "W",
        .x => "X",
        .y => "Y",
        .z => "Z",
        .f1 => "F1",
        .f3 => "F3",
        .f5 => "F5",
        .f6 => "F6",
        .f11 => "F11",
        .comma => ",",
        .period => ".",
        .home => "Home",
        .end => "End",
        .delete => "Delete",
        .escape => "Esc",
        .slash => "/",
        .grave => "`",
        .one => "1",
        .two => "2",
        .three => "3",
        .four => "4",
        .five => "5",
        .six => "6",
        .seven => "7",
        .eight => "8",
        .nine => "9",
        else => @tagName(key),
    };
}

test "every entry has a description and a binding worth showing" {
    for (table) |entry| {
        try std.testing.expect(entry.description.len > 0);
        switch (entry.binding) {
            .gesture => |text| try std.testing.expect(text.len > 0),
            .chord, .digits => {},
        }
    }
}

test "no chord is bound twice" {
    // Two rows MAY share an action (Ctrl+Y and Ctrl+Shift+Z both redo), but no
    // two rows may share a chord: the second would be unreachable, and the F1
    // sheet would show a key that does nothing. A `.digits` row is its nine
    // (eighteen, with the keypad) chords, so `Ctrl+3` elsewhere is caught too.
    for (table, 0..) |entry, index| {
        var mine: [digit_keys.len]Chord = undefined;
        for (chordsOf(entry.binding, &mine)) |chord| {
            for (table[index + 1 ..]) |other| {
                var theirs: [digit_keys.len]Chord = undefined;
                for (chordsOf(other.binding, &theirs)) |other_chord| {
                    if (chord.eql(other_chord)) {
                        std.debug.print("duplicate binding for {s}\n", .{entry.description});
                        return error.DuplicateBinding;
                    }
                }
            }
        }
    }
}

test "every action in the enum is reachable from the table" {
    // The other direction of the same guard: an action nobody can invoke is
    // dead code the F1 sheet would never mention.
    inline for (@typeInfo(Action).@"enum".field_names) |name| {
        const action = @field(Action, name);
        var found = false;
        for (table) |entry| {
            if (entry.action) |bound| {
                if (bound == action) found = true;
            }
        }
        if (!found) {
            std.debug.print("action {s} has no binding\n", .{name});
            return error.UnboundAction;
        }
    }
}

test "lookup matches a chord exactly, modifiers included" {
    // The platform's primary modifier: Cmd on macOS, Ctrl elsewhere.
    const ctrl: dvui.enums.Mod = primary_mod;
    const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(primary_mod) | @backingInt(dvui.enums.Mod.lshift)));
    const none: dvui.enums.Mod = .none;

    try std.testing.expectEqual(Action.undo, lookup(.z, ctrl).?);
    // Ctrl+Shift+Z is redo, not undo: the shift is part of the chord.
    try std.testing.expectEqual(Action.redo, lookup(.z, ctrl_shift).?);
    // A bare Z is nothing at all.
    try std.testing.expect(lookup(.z, none) == null);
    // …and a bare W is the move gizmo, but Ctrl+W is not.
    try std.testing.expectEqual(Action.gizmo_translate, lookup(.w, none).?);
    try std.testing.expect(lookup(.w, ctrl) == null);
    // `?` needs shift; a bare slash does not open the sheet.
    try std.testing.expectEqual(Action.show_shortcuts, lookup(.slash, .lshift).?);
    try std.testing.expect(lookup(.slash, none) == null);
    // The harness chords are the shifted forms of keys already bound: Ctrl+S
    // saves the scene, Ctrl+Shift+S snapshots the live world; a bare R is the
    // scale gizmo, Ctrl+Shift+R records.
    // The three are `.window` rows: they work from any pane.
    try std.testing.expectEqual(Action.save_scene, lookupWindow(.s, ctrl).?);
    try std.testing.expectEqual(Action.snapshot, lookupWindow(.s, ctrl_shift).?);
    try std.testing.expectEqual(Action.gizmo_scale, lookup(.r, none).?);
    try std.testing.expectEqual(Action.toggle_record, lookupWindow(.r, ctrl_shift).?);
    try std.testing.expectEqual(Action.select_all, lookup(.a, ctrl).?);
    try std.testing.expectEqual(Action.add_entity, lookup(.a, ctrl_shift).?);
    // The right-hand modifiers are the same modifiers.
    try std.testing.expectEqual(Action.undo, lookup(.z, if (primary_is_command) .rcommand else .rcontrol).?);
}

test "chords print the way a keyboard reads" {
    var buffer: [32]u8 = undefined;
    // The primary modifier is Cmd on macOS and Ctrl elsewhere.
    try std.testing.expectEqualStrings(primary_name ++ "+Z", chordText(&buffer, .undo));
    try std.testing.expectEqualStrings("W", chordText(&buffer, .gizmo_translate));
    try std.testing.expectEqualStrings("F1", chordText(&buffer, .show_shortcuts));
    try std.testing.expectEqualStrings("Delete", chordText(&buffer, .delete));
    try std.testing.expectEqualStrings("Home", chordText(&buffer, .frame_scene));
    try std.testing.expectEqualStrings(primary_name ++ "+Shift+R", chordText(&buffer, .toggle_record));
    try std.testing.expectEqualStrings(primary_name ++ "+Shift+S", chordText(&buffer, .snapshot));
    try std.testing.expectEqualStrings(primary_name ++ "+Shift+A", chordText(&buffer, .add_entity));
    try std.testing.expectEqualStrings(primary_name ++ "+Shift+Z", bindingText(&buffer, .{ .chord = .{ .key = .z, .ctrl = true, .shift = true } }));
    try std.testing.expectEqualStrings("Alt + drag", bindingText(&buffer, .{ .gesture = "Alt + drag" }));
    // The two chords macOS keeps for itself in their Cmd form stay on Ctrl everywhere.
    try std.testing.expectEqualStrings("Ctrl+F5", chordText(&buffer, .play_from_here));
    try std.testing.expectEqualStrings("Ctrl+`", chordText(&buffer, .toggle_logs));
}

test "a chord fires on the platform's primary modifier alone: Cmd on macOS, Ctrl elsewhere" {
    const undo = Chord{ .key = .z, .ctrl = true };
    const primary: dvui.enums.Mod = if (primary_is_command) .lcommand else .lcontrol;
    try std.testing.expect(undo.matches(.z, primary));
    try std.testing.expect(!undo.matches(.z, .none));
    if (primary_is_command) {
        // On a Mac Ctrl+Z is not undo, and Cmd+Ctrl+Z is neither.
        try std.testing.expect(!undo.matches(.z, .lcontrol));
        try std.testing.expect(!undo.matches(.z, @fromBackingInt(@backingInt(dvui.enums.Mod.lcommand) | @backingInt(dvui.enums.Mod.lcontrol))));
        // Cmd+` and Cmd+F5 belong to macOS: those two chords take Ctrl.
        const logs = Chord{ .key = .grave, .ctrl = true };
        try std.testing.expect(logs.matches(.grave, .lcontrol));
        try std.testing.expect(!logs.matches(.grave, .lcommand));
    }
    try std.testing.expect(primaryHeld(primary));
    try std.testing.expect(!primaryHeld(.none));
}

test "the F1 sheet can be grouped without losing a row" {
    var seen: usize = 0;
    inline for (@typeInfo(Group).@"enum".field_names) |name| {
        const group = @field(Group, name);
        try std.testing.expect(group.title().len > 0);
        for (table) |entry| {
            if (entry.group == group) seen += 1;
        }
    }
    try std.testing.expectEqual(table.len, seen);
}

test "Home and End are claimed early; every other key waits its turn" {
    // The two keys dvui's own text widgets bind (`line_start` / `line_end`),
    // which is why they looked dead in the editor while `F` beside them worked.
    try std.testing.expectEqual(Action.frame_scene, earlyClaim(.home, .none).?);
    try std.testing.expectEqual(Action.drop_to_surface, earlyClaim(.end, .none).?);

    // Everything else is dispatched at the end of the frame, after each widget
    // has had its chance — the ordering rule the tree's arrow keys depend on.
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.f, .none));
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.w, .none));
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.delete, .none));
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.a, primary_mod));
    // A key bound to nothing is claimed by nobody.
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.j, .none));
    // A chord still matches exactly: Ctrl+Home is not "frame the scene".
    try std.testing.expectEqual(@as(?Action, null), earlyClaim(.home, primary_mod));
}

test "the picture's shortcuts are the selection's and the view's, never a window chord" {
    // What a capturing game screen silences (`actsOnThePicture`): the rows the
    // coordinator's ruling named, and nothing that works from anywhere in the
    // window — Ctrl+P, Ctrl+K, Ctrl+`, the saved views — nor undo, redo, save.
    for (table) |entry| {
        const action = entry.action orelse continue;
        if (entry.scope == .window) try std.testing.expect(!actsOnThePicture(action));
    }
    for ([_]Action{ .undo, .redo, .save_scene, .show_shortcuts, .toggle_drawer, .add_entity, .snapshot, .toggle_record }) |kept| {
        try std.testing.expect(!actsOnThePicture(kept));
    }
    for ([_]Action{ .gizmo_translate, .gizmo_rotate, .gizmo_scale, .gizmo_none, .toggle_space, .frame_selection, .frame_scene, .drop_to_surface, .select_all, .duplicate, .delete }) |silenced| {
        try std.testing.expect(actsOnThePicture(silenced));
    }
}

test {
    _ = @import("shortcuts_tests.zig");
}

test "every early claim is the same action the table dispatches" {
    // Two dispatch points, one meaning: an early row must not be able to say
    // something different from the row the F1 sheet shows.
    for (early) |action| {
        const chord = chordFor(action) orelse return error.EarlyActionHasNoChord;
        try std.testing.expectEqual(action, lookup(chord.key, .none).?);
        try std.testing.expectEqual(action, earlyClaim(chord.key, .none).?);
    }
}
