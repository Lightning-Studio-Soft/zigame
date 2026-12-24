//! **From a keyboard to the field that is typed in** (docs/UI.md -> "Typing").
//!
//! A host hands over what its system made of the keys, `typeText` for letters and
//! what is pasted, `composeText` for what an input method has so far; which keys are
//! down it says as it always did. While a field is typed in the whole keyboard is the
//! field's: every key is held back from the game and from the menus
//! (`InputSnapshot.latchKey`), so a W in a chat is no step forward.
//!
//! What was typed is input like any other: it lands on the next stepped frame, a
//! recording keeps it and a test sends it (`inject_input`, kind `text`). What an
//! input method has so far is only drawn.
const std = @import("std");
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");
const action_map = @import("../runtime/action_map.zig");
const input_snapshot = @import("../scripting/input.zig");
const Session = @import("ops.zig").Session;
const screen_ops = @import("screen_ops.zig");
const inject_mod = @import("../harness/input.zig");
const log = @import("../util/log.zig").scoped(.ops);

const InputSnapshot = input_snapshot.InputSnapshot;
const Key = ui.typing.Key;

/// What each key a field knows is called.
const key_names = std.enums.EnumArray(Key, []const u8).init(.{
    .left = "Left",
    .right = "Right",
    .up = "Up",
    .down = "Down",
    .home = "Home",
    .end = "End",
    .page_up = "PageUp",
    .page_down = "PageDown",
    .backspace = "Backspace",
    .delete = "Delete",
    .enter = "Return",
    .tab = "Tab",
    .escape = "Escape",
    .a = "A",
    .c = "C",
    .v = "V",
    .x = "X",
    .y = "Y",
    .z = "Z",
});

/// Keys that say something again while they are held.
const repeating = std.EnumSet(Key).initMany(&.{ .left, .right, .up, .down, .page_up, .page_down, .backspace, .delete, .enter, .y, .z });
/// Frames a key is held before it does, and between two times after that.
const repeat_delay: u32 = 24;
const repeat_interval: u32 = 2;

/// The keys that stay the game's while somebody types.
const free_keys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12" };

/// Where what is copied out of a field goes besides the engine's own keeping: the
/// system's clipboard. A host that has one hands it over (`useClipboard`), and
/// feeds what is pasted as text (`typeText`).
pub const Clipboard = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// A key that was down as typing began: a system goes on typing the letter of a key
/// that is held, and the one that opened a chat is no part of a line.
const Stale = struct {
    name: [input_snapshot.max_name_len + 1]u8 = @splat(0),
    len: u8 = 0,
    is_held: bool = true,

    fn slice(self: *const Stale) []const u8 {
        return self.name[0..self.len];
    }

    /// Whether the system makes text of it.
    fn isLetter(self: *const Stale) bool {
        const name = self.slice();
        const length = std.unicode.utf8ByteSequenceLength(name[0]) catch return false;
        return length == name.len or std.ascii.eqlIgnoreCase(name, "Space") or std.ascii.startsWithIgnoreCase(name, "Keypad ");
    }
};

/// What of the keyboard a `Session` keeps.
pub const State = struct {
    allocator: std.mem.Allocator,
    /// Typed since the last stepped frame, and whether a field has read it.
    text: std.ArrayList(u8) = .empty,
    is_read: bool = false,
    /// A key that edits went down since then, and what was typed after it: a frame reads the
    /// letters before the keys, so these are the next one's.
    has_edited: bool = false,
    later: std.ArrayList(u8) = .empty,
    /// What an input method has so far, when that has changed.
    composed: std.ArrayList(u8) = .empty,
    compose_start: usize = 0,
    compose_length: usize = 0,
    is_composed_new: bool = false,
    /// Down now, down the frame before, and gone down since a frame was stepped.
    down: std.EnumSet(Key) = .empty,
    was_down: std.EnumSet(Key) = .empty,
    went_down: std.EnumSet(Key) = .empty,
    /// The key that is held and says itself again.
    again: ?Key = null,
    held_for: u32 = 0,
    shift: bool = false,
    control: bool = false,
    command: bool = false,
    option: bool = false,
    is_typing: bool = false,
    /// This is the first frame of it.
    is_first: bool = false,
    stale: [8]Stale = @splat(.{}),
    stale_count: u8 = 0,
    /// A key went down that was not down as typing began.
    is_key_new: bool = false,
    /// A pad was used last, and not the keyboard or the mouse.
    is_pad: bool = false,
    /// What was copied or cut last.
    kept: std.ArrayList(u8) = .empty,
    clipboard: ?Clipboard = null,
    /// What this frame's field reads; lives as long as the frame.
    keys: ui.typing.Keys = .{},

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *State) void {
        self.text.deinit(self.allocator);
        self.later.deinit(self.allocator);
        self.composed.deinit(self.allocator);
        self.kept.deinit(self.allocator);
        self.* = undefined;
    }

    fn isStale(self: *const State, name: []const u8) bool {
        for (self.stale[0..self.stale_count]) |*held| if (std.ascii.eqlIgnoreCase(held.slice(), name)) return true;
        return false;
    }
};

// ─── From a host, a recording or a test ──────────────────────────────────────

/// **Whether a field is typed in now**: a host then lets its system make text of the
/// keys, and brings up what a phone types with.
pub fn isTyping(self: *const Session) bool {
    return self.screens.typingIn() != null;
}

/// Whether a pad does it, with the keyboard on the screen (`keyboard_ops.zig`): a
/// system then keeps its own away.
pub fn isPadTyping(self: *const Session) bool {
    return self.screen_state.typing.is_pad and isTyping(self);
}

/// Letters as the system made them of the keys, or what is pasted. They go into the
/// field in the next stepped frame, and into the recording that is being made.
pub fn typeText(self: *Session, text: []const u8) void {
    typeLater(self);
    const state = &self.screen_state.typing;
    if (state.has_edited) {
        if (state.later.items.len + text.len <= ui.edit.max_bytes) state.later.appendSlice(state.allocator, text) catch {};
        return;
    }
    typeNow(self, text);
}

/// A key went down, for a host that hears of keys and letters in their order: a Backspace
/// takes the letter that was typed before it, however long the frame is.
pub fn keyTyped(self: *Session, name: []const u8) void {
    if (!isTyping(self)) return;
    for (std.enums.values(Key)) |key| switch (key) {
        // With Ctrl, and then they type nothing.
        .a, .c, .v, .x, .y, .z => {},
        else => if (std.ascii.eqlIgnoreCase(key_names.get(key), name)) {
            typeLater(self);
            self.screen_state.typing.has_edited = true;
        },
    };
}

/// What was typed after a key, once a frame has read that key.
pub fn typeLater(self: *Session) void {
    const state = &self.screen_state.typing;
    if (state.has_edited or state.later.items.len == 0) return;
    var held = state.later;
    state.later = .empty;
    defer held.deinit(state.allocator);
    typeNow(self, held.items);
}

fn typeNow(self: *Session, text: []const u8) void {
    const taken = put(self, text);
    if (taken.len == 0) return;
    if (self.recorder) |recording| recording.addInput(self.frame, .{ .kind = .text, .name = taken }) catch {
        log.warn("the recording ran out of memory; what was typed is missing in it", .{});
    };
}

/// The same from `inject_input`, a play test or a recording that is played.
pub fn submit(self: *Session, request: inject_mod.Request) inject_mod.Error!void {
    if (put(self, request.name).len == 0) return error.UnknownInput;
}

/// Whole characters of `text` onto what waits; what there was no room for, and what
/// is no text at all, stays out.
fn put(self: *Session, text: []const u8) []const u8 {
    const state = &self.screen_state.typing;
    const start = state.text.items.len;
    var index: usize = 0;
    while (index < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const letter = text[index..@min(index + length, text.len)];
        if (!std.unicode.utf8ValidateSlice(letter)) {
            index += 1;
            continue;
        }
        if (state.text.items.len + letter.len > ui.edit.max_bytes) break;
        state.text.appendSlice(state.allocator, letter) catch break;
        index += letter.len;
    }
    return state.text.items[start..];
}

/// What an input method has so far, and which characters of it are being chosen.
/// Empty when it is done; what it came to is typed.
pub fn composeText(self: *Session, text: []const u8, start: usize, length: usize) void {
    const state = &self.screen_state.typing;
    state.composed.clearRetainingCapacity();
    state.composed.appendSlice(state.allocator, text) catch return;
    state.compose_start = start;
    state.compose_length = length;
    state.is_composed_new = true;
}

/// Give what is copied to the system. The clipboard outlives the session, or is taken
/// back with null.
pub fn useClipboard(self: *Session, clipboard: ?Clipboard) void {
    self.screen_state.typing.clipboard = clipboard;
}

/// What is chosen in the field that is typed in, for a host that copies by itself;
/// nothing of a password.
pub fn chosenText(self: *const Session) []const u8 {
    const instance = self.screens.typingIn() orelse return "";
    const field = instance.world.getComponent(instance.view.typing, components.TextField) orelse return "";
    const held = instance.view.typed() orelse return "";
    return if (field.password) "" else held.edit.chosenText();
}

/// Where the caret is in the window's pixels: an input method puts its list there.
pub fn caretRect(self: *Session) ?ui.layout.Rect {
    const instance = self.screens.typingIn() orelse return null;
    const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return null;
    for (nodes) |*node| if (node.part == .caret) return node.rect;
    return null;
}

// ─── Before a key is an action ───────────────────────────────────────────────

/// **Player 1's keyboard**, the first of a frame. `live` is the snapshot the host
/// feeds when `snapshot` is a copy of it.
pub fn take(self: *Session, snapshot: *InputSnapshot, live: ?*InputSnapshot) void {
    const state = &self.screen_state.typing;
    if (!isTyping(self)) {
        state.is_typing = false;
        state.down = .empty;
        state.is_composed_new = false;
        return noteDevice(self, snapshot);
    }
    state.is_first = !state.is_typing;
    state.is_typing = true;
    if (state.is_first) {
        state.went_down = .empty;
        state.again = null;
        state.stale_count = 0;
        state.is_key_new = false;
    }
    dropStale(state);
    state.was_down = state.down;
    state.down = .empty;
    state.shift = false;
    state.control = false;
    state.command = false;
    state.option = false;
    takeOther(self, snapshot, live);
}

/// …and what every other player at this machine has of it: the keyboard may be
/// anybody's.
pub fn takeOther(self: *Session, snapshot: *InputSnapshot, live: ?*InputSnapshot) void {
    const state = &self.screen_state.typing;
    noteDevice(self, snapshot);
    if (!isTyping(self)) return;
    if (state.is_first) keepStale(state, snapshot);
    for (state.stale[0..state.stale_count]) |*held| {
        if (snapshot.isHeld(held.slice())) held.is_held = true;
    }
    for (std.enums.values(Key)) |key| {
        const name = key_names.get(key);
        if (!snapshot.isHeld(name) or state.isStale(name)) continue;
        state.down.insert(key);
        if (!state.was_down.contains(key)) state.went_down.insert(key);
    }
    // The right Alt of many keyboards says Ctrl too, and types letters.
    const is_alt_graph = snapshot.isHeld("Right Alt");
    if (snapshot.isHeld("Left Shift") or snapshot.isHeld("Right Shift")) state.shift = true;
    if ((snapshot.isHeld("Left Ctrl") or snapshot.isHeld("Right Ctrl")) and !is_alt_graph) state.control = true;
    if (snapshot.isHeld("Left GUI") or snapshot.isHeld("Right GUI")) state.command = true;
    if (snapshot.isHeld("Left Alt")) state.option = true;
    var rows = snapshot.keyRows();
    while (rows.next()) |row| {
        if (!row.down or !isTypedKey(row.slice())) continue;
        if (!row.was_down and !state.isStale(row.slice())) state.is_key_new = true;
        // Held back from everybody else: the players' actions read these next.
        snapshot.latchKey(row.slice());
        if (live) |fed| fed.latchKey(row.slice());
    }
}

/// Whether a key is one of the keyboard's that types or edits: not a pad's button,
/// not the pointer's.
pub fn isTypedKey(name: []const u8) bool {
    if (isPadButton(name) or std.ascii.startsWithIgnoreCase(name, "Mouse")) return false;
    for (free_keys) |key| if (std.ascii.eqlIgnoreCase(key, name)) return false;
    return true;
}

pub fn isPadButton(name: []const u8) bool {
    for (action_map.gamepad_buttons) |button| if (std.ascii.eqlIgnoreCase(button, name)) return true;
    return false;
}

/// Whether the hands are on a pad, by what went down last.
fn noteDevice(self: *Session, snapshot: *InputSnapshot) void {
    const state = &self.screen_state.typing;
    // The mouse presses the keys of a keyboard on the screen too.
    const has_keyboard = self.screens.keyboard() != null;
    var rows = snapshot.keyRows();
    while (rows.next()) |row| {
        if (!row.down or row.was_down or row.latched) continue;
        if (has_keyboard and std.ascii.startsWithIgnoreCase(row.slice(), "Mouse")) continue;
        state.is_pad = isPadButton(row.slice());
    }
    for (action_map.gamepad_axes) |axis| if (@abs(snapshot.axis(axis)) > 0.6) {
        state.is_pad = true;
    };
}

fn keepStale(state: *State, snapshot: *InputSnapshot) void {
    var rows = snapshot.keyRows();
    while (rows.next()) |row| {
        // One that goes down in this very frame is typing already. (A key that a
        // window took reads as up, whoever holds it.)
        if (!row.down or (!row.was_down and !row.latched)) continue;
        if (!isTypedKey(row.slice()) or state.stale_count == state.stale.len) continue;
        const held = &state.stale[state.stale_count];
        held.* = .{ .len = row.len };
        @memcpy(held.name[0..row.len], row.slice());
        state.stale_count += 1;
    }
}

/// Those that nobody held in the last frame are keys like any other again.
fn dropStale(state: *State) void {
    var index: usize = 0;
    while (index < state.stale_count) {
        const held = &state.stale[index];
        if (held.is_held) {
            held.is_held = false;
            index += 1;
            continue;
        }
        state.stale_count -= 1;
        held.* = state.stale[state.stale_count];
    }
}

// ─── As the screens read it ──────────────────────────────────────────────────

/// What the field reads in this stepped frame; `null` when none is typed in.
pub fn read(self: *Session) ?*const ui.typing.Keys {
    const state = &self.screen_state.typing;
    const instance = self.screens.typingIn() orelse return null;
    const field = instance.view.typed() orelse return null;
    if (state.is_composed_new) {
        field.edit.compose(state.composed.items, state.compose_start, state.compose_length) catch {};
        state.is_composed_new = false;
        instance.view.touch();
    }
    // What the key that opened this field still types is none of it.
    if (!state.is_key_new) for (state.stale[0..state.stale_count]) |*held| {
        if (held.isLetter()) state.text.clearRetainingCapacity();
    };
    var pressed = state.went_down;
    state.went_down = .empty;
    var went = pressed.iterator();
    while (went.next()) |key| if (repeating.contains(key)) {
        state.again = key;
        state.held_for = 0;
    };
    if (state.again) |key| {
        if (!state.down.contains(key)) {
            state.again = null;
        } else {
            state.held_for += 1;
            if (state.held_for > repeat_delay and (state.held_for - repeat_delay) % repeat_interval == 0) pressed.insert(key);
        }
    }
    state.keys = .{
        .pressed = pressed,
        .shift = state.shift,
        .control = state.control,
        .command = state.command,
        .option = state.option,
        .text = state.text.items,
        // A system's clipboard has it already, and hands it over as text.
        .kept = if (state.clipboard == null) state.kept.items else "",
    };
    state.is_read = true;
    return &state.keys;
}

/// The screens have read this frame: what was copied goes to the clipboard.
pub fn finish(self: *Session) void {
    const state = &self.screen_state.typing;
    // A field that this very frame opened gets it in the next one.
    const waits = !state.is_read and isTyping(self);
    if (!state.is_read and !waits and state.text.items.len != 0) {
        // Never which: a field that has just gone may have been a password's.
        log.warn("{d} letters were typed and no field is typed in", .{ui.graphemes.count(state.text.items)});
    }
    if (!waits) {
        state.text.clearRetainingCapacity();
        state.has_edited = false;
    }
    state.is_read = false;
    for (self.screens.shown()) |instance| {
        const copied = instance.view.copied.items;
        if (copied.len == 0) continue;
        state.kept.clearRetainingCapacity();
        state.kept.appendSlice(state.allocator, copied) catch {};
        if (state.clipboard) |clipboard| clipboard.write(clipboard.ctx, copied);
        instance.view.copied.clearRetainingCapacity();
    }
}

test {
    _ = @import("typing_ops_tests.zig");
}
