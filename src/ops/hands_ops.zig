//! **Whose press it is, a screen's or the game's** (docs/UI.md -> "Windows over a
//! running game").
//!
//! A bag, a chat or an action bar answers the mouse while the game plays on
//! (`Screen.interactive`). Its presses are taken here, from the raw keys and
//! before the project's input map makes actions of them, and held back from the
//! game (`InputSnapshot.latchKey`): a click on a bag is not also a shot. A press
//! belongs to whoever it began on until it is let go, so a camera turned with the
//! right button never stops because the pointer came over a window.
//!
//! In a networked match the same is done to the keys this machine's frame is made
//! of (`input_ops.captureInputPages`), so what a window took is never sent.
const std = @import("std");
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");
const InputSnapshot = @import("../scripting/input.zig").InputSnapshot;
const input_map = @import("../runtime/input_map.zig");
const carry_ops = @import("carry_ops.zig");
const player_ops = @import("player_ops.zig");
const screen_ops = @import("screen_ops.zig");
const typing_ops = @import("typing_ops.zig");
const Session = @import("ops.zig").Session;

/// The pointer's buttons, as the input map names them.
const buttons = [_][]const u8{ "Mouse1", "Mouse2", "Mouse3" };

/// What works a window with the focus besides the four directions.
const Press = enum { accept, back };
/// The actions behind them: the four in `Direction` order, then `Press`.
const walk_actions = [_][]const u8{ "ui_up", "ui_down", "ui_left", "ui_right", "ui_accept", "ui_back" };

/// Keys of those actions that stay the game's while it plays on: a hand walks,
/// jumps and pauses with them.
const playing_keys = [_][]const u8{ "W", "A", "S", "D", "Space", "Escape" };
/// What turns the page of a window with the focus, and goes to its ends.
const page_keys = [_][]const u8{ "PageUp", "PageDown", "Home", "End" };
/// What turns the tabs of one that has any, the page before first.
const tab_keys = [_][]const u8{ "leftshoulder", "rightshoulder" };
/// What pins the tooltip that is up.
pub const pin_button = "rightstick";
/// What asks for the menu of the thing with the focus: a pad's north, the key a keyboard
/// has for it (SDL knows two), and Shift+F10.
pub const menu_buttons = [_][]const u8{ "north", "Application", "Menu" };
/// What takes the thing with the focus into the hand: a pad's west, and Ctrl+X.
pub const grab_button = "west";
/// What goes on to the next window: a pad's left stick pressed, and F6.
pub const next_buttons = [_][]const u8{ "leftstick", "F6" };
/// What moves a window that a pad has hold of, and what makes it bigger.
const stick_axes = [_][]const u8{ "leftx", "lefty", "rightx", "righty" };

/// What this machine's hands do, as the screens read it once a stepped frame.
/// Presses are kept until they have been read: a match that waits for a peer has
/// frames that step nothing.
pub const Hands = struct {
    /// Where the pointer is, in the window's pixels, or null.
    pointer: ?[2]f32 = null,
    /// Notches the wheel turned.
    wheel: f32 = 0,
    down: [buttons.len]bool = @splat(false),
    clicked: [buttons.len]bool = @splat(false),
    /// Its press began on a window over the running game.
    claimed: [buttons.len]bool = @splat(false),
    /// Escape went down.
    escaped: bool = false,
    was_escape: bool = false,
    /// What walks a window that has the focus, and what did the frame before.
    walks: [walk_actions.len]bool = @splat(false),
    walked: [walk_actions.len]bool = @splat(false),
    pages: [page_keys.len]bool = @splat(false),
    paged: [page_keys.len]bool = @splat(false),
    /// The page before, and the next one.
    tabs: [2]bool = @splat(false),
    tabbed: [2]bool = @splat(false),
    /// A pad's right stick, pressed.
    pins: bool = false,
    pinned: bool = false,
    /// One of `menu_buttons`.
    asks: bool = false,
    asked: bool = false,
    grabs: bool = false,
    grabbed: bool = false,
    /// One of `next_buttons`.
    nexts: bool = false,
    turned: bool = false,
    /// `stick_axes`, while a pad has hold of a window: the game gets neither then.
    sticks: [stick_axes.len]f32 = @splat(0),
    /// Such a window had the keys the frame before: what was down when it came up
    /// is not a press on it.
    had_keys: bool = false,

    /// Which of the four ways are held.
    pub fn directions(self: *const Hands) [4]bool {
        return self.walks[0..4].*;
    }

    pub fn pressed(self: *const Hands, press: Press) bool {
        const index = 4 + @as(usize, @backingInt(press));
        return self.had_keys and self.walks[index] and !self.walked[index];
    }

    /// Page Up and Page Down held.
    pub fn turns(self: *const Hands) [4]bool {
        return .{ self.pages[0], self.pages[1], false, false };
    }

    /// End (1) and Home (−1) pressed.
    pub fn edge(self: *const Hands) i8 {
        if (!self.had_keys) return 0;
        return @as(i8, @intFromBool(self.pages[3] and !self.paged[3])) - @intFromBool(self.pages[2] and !self.paged[2]);
    }

    /// The next page of its tabs (1), or the one before (−1).
    pub fn tab(self: *const Hands) i8 {
        if (!self.had_keys) return 0;
        return @as(i8, @intFromBool(self.tabs[1] and !self.tabbed[1])) - @intFromBool(self.tabs[0] and !self.tabbed[0]);
    }

    /// The tooltip that is up is to stay.
    pub fn pin(self: *const Hands) bool {
        return self.had_keys and self.pins and !self.pinned;
    }

    /// The menu of what has the focus is asked for.
    pub fn menu(self: *const Hands) bool {
        return self.had_keys and self.asks and !self.asked;
    }

    /// The thing with the focus is to be taken into the hand.
    pub fn grab(self: *const Hands) bool {
        return self.had_keys and self.grabs and !self.grabbed;
    }

    /// The next window is to have the keys.
    pub fn next(self: *const Hands) bool {
        return self.had_keys and self.nexts and !self.turned;
    }

    /// The screens have read this frame. `has_keys`: a window had the focus in it.
    pub fn read(self: *Hands, has_keys: bool) void {
        self.wheel = 0;
        self.clicked = @splat(false);
        self.escaped = false;
        self.walked = self.walks;
        self.walks = @splat(false);
        self.paged = self.pages;
        self.pages = @splat(false);
        self.tabbed = self.tabs;
        self.tabs = @splat(false);
        self.pinned = self.pins;
        self.pins = false;
        self.asked = self.asks;
        self.asks = false;
        self.grabbed = self.grabs;
        self.grabs = false;
        self.turned = self.nexts;
        self.nexts = false;
        self.sticks = @splat(0);
        self.had_keys = has_keys;
    }
};

/// The hands of a new world: what is down now was pressed before it, and is no
/// press on anything in it.
pub fn reset(self: *Session) void {
    var hands = Hands{};
    if (self.scripts) |scripts| {
        for (buttons, &hands.down) |name, *down| down.* = scripts.input.isHeld(name);
        hands.was_escape = scripts.input.isHeld("Escape");
    }
    self.screen_state.hands = hands;
}

/// Whether a window over the running game may take anything: one is up, and no
/// menu has the whole of the input already.
fn mayTake(self: *const Session) bool {
    return !self.screens.capturesInput() and self.screens.isInteractive();
}

/// **Player 1's keys and this machine's pointer**, before they are actions. `live`
/// is the snapshot the host feeds when `snapshot` is a copy of it.
pub fn take(self: *Session, snapshot: *InputSnapshot, live: ?*InputSnapshot) void {
    const hands = &self.screen_state.hands;
    const takes = mayTake(self);
    typing_ops.take(self, snapshot, live);
    hands.pointer = pointerOf(self, snapshot);
    hands.wheel = snapshot.axis(input_map.mouse_wheel_axis);
    // While somebody types, Escape is the way out of the field.
    const escape = snapshot.isHeld("Escape");
    if (escape and !hands.was_escape and !typing_ops.isTyping(self)) hands.escaped = true;
    hands.was_escape = escape;
    for (buttons, 0..) |name, index| {
        const down = snapshot.isHeld(name);
        if (down and !hands.down[index]) {
            hands.clicked[index] = true;
            const window = if (takes) windowUnder(self) else null;
            hands.claimed[index] = window != null;
            // The window that is pressed comes to the front of its layer, but for a press
            // that only puts back what is in the hand.
            if (window) |pressed| if (!carry_ops.isCarrying(self)) self.screens.raise(pressed);
        }
        if (!down) hands.claimed[index] = false;
        hands.down[index] = down;
        if (hands.claimed[index]) hold(name, snapshot, live);
    }
    if (hands.wheel != 0 and takes and windowUnder(self) != null) {
        snapshot.setAxis(input_map.mouse_wheel_axis, 0) catch {};
        if (live) |fed| fed.setAxis(input_map.mouse_wheel_axis, 0) catch {};
    }
    walk(self, 1, snapshot, live);
}

/// The same of any other player at this machine: the keyboard while a field is typed
/// in, and what walks a window with the focus.
pub fn takeOther(self: *Session, slot: u8, snapshot: *InputSnapshot) void {
    typing_ops.takeOther(self, snapshot, null);
    walk(self, slot, snapshot, null);
}

/// The d-pad and the buttons that walk a window with the focus, whoever presses them: the
/// ones that player goes by (`player_ops.mapOf`).
fn walk(self: *Session, slot: u8, snapshot: *InputSnapshot, live: ?*InputSnapshot) void {
    if (!mayTake(self) or self.screens.keys() == null) return;
    const hands = &self.screen_state.hands;
    const is_typing = typing_ops.isTyping(self);
    const map = player_ops.mapOf(self, slot);
    for (walk_actions, 0..) |action_name, index| {
        const action = map.find(action_name) orelse continue;
        for (action.slice()) |*binding| {
            const name = binding.getName();
            if (binding.source == .axis or binding.source == .mouse or isPlayingKey(name)) continue;
            if (is_typing and typing_ops.isTypedKey(name)) continue;
            if (!snapshot.isHeld(name)) continue;
            hands.walks[index] = true;
            hold(name, snapshot, live);
        }
    }
    if (is_typing) return;
    for (page_keys, &hands.pages) |name, *turned| {
        if (!snapshot.isHeld(name)) continue;
        turned.* = true;
        hold(name, snapshot, live);
    }
    // The right stick's own button is the game's, except over a window that has
    // tooltips.
    const window = self.screens.keys().?;
    if (window.world.entitiesWith(components.Tooltip).len != 0 and snapshot.isHeld(pin_button)) {
        hands.pins = true;
        hold(pin_button, snapshot, live);
    }
    // And north, except over one that has menus.
    if (window.world.entitiesWith(components.ContextMenu).len != 0) {
        for (menu_buttons) |name| {
            if (!snapshot.isHeld(name)) continue;
            hands.asks = true;
            hold(name, snapshot, live);
        }
        if (snapshot.isHeld("F10") and (snapshot.isHeld("Left Shift") or snapshot.isHeld("Right Shift"))) {
            hands.asks = true;
            hold("F10", snapshot, live);
        }
    }
    // West is the game's as well, except over one that has something to take, and while
    // something is in the hand.
    if (window.world.entitiesWith(components.Draggable).len != 0 or carry_ops.isCarrying(self)) {
        if (snapshot.isHeld(grab_button)) {
            hands.grabs = true;
            hold(grab_button, snapshot, live);
        }
        if (snapshot.isHeld("X") and (snapshot.isHeld("Left Ctrl") or snapshot.isHeld("Right Ctrl"))) {
            hands.grabs = true;
            hold("X", snapshot, live);
        }
    }
    // Both sticks are, except while one of them moves the window.
    if (window.view.windows.held) |held| if (held.by_keys) for (stick_axes, &hands.sticks) |name, *push| {
        const value = snapshot.axis(name);
        if (@abs(value) > @abs(push.*)) push.* = value;
        snapshot.setAxis(name, 0) catch {};
        if (live) |fed| fed.setAxis(name, 0) catch {};
    };
    // And the left stick's own button, except where there is another window to go to.
    if (self.screens.canTurn()) for (next_buttons) |name| {
        if (!snapshot.isHeld(name)) continue;
        hands.nexts = true;
        hold(name, snapshot, live);
    };
    // So are the shoulder buttons, except over one that has tabs.
    if (!hasTabs(window)) return;
    for (tab_keys, &hands.tabs) |name, *turned| {
        if (!snapshot.isHeld(name)) continue;
        turned.* = true;
        hold(name, snapshot, live);
    }
    if (!snapshot.isHeld("Tab") or !(snapshot.isHeld("Left Ctrl") or snapshot.isHeld("Right Ctrl"))) return;
    const goes_back = snapshot.isHeld("Left Shift") or snapshot.isHeld("Right Shift");
    hands.tabs[if (goes_back) 0 else 1] = true;
    hold("Tab", snapshot, live);
}

fn hasTabs(instance: *const ui.Instance) bool {
    for (instance.world.entitiesWith(components.Tabs)) |entity| {
        const tabs = instance.world.getComponent(entity, components.Tabs) orelse continue;
        if (tabs.shoulders and tabs.visible) return true;
    }
    return false;
}

fn isPlayingKey(name: []const u8) bool {
    for (playing_keys) |key| if (std.ascii.eqlIgnoreCase(key, name)) return true;
    return false;
}

fn hold(name: []const u8, snapshot: *InputSnapshot, live: ?*InputSnapshot) void {
    snapshot.latchKey(name);
    if (live) |fed| fed.latchKey(name);
}

/// Where the pointer is, or null: nobody has moved one yet, or the game has it
/// locked to turn a camera.
fn pointerOf(self: *const Session, snapshot: *const InputSnapshot) ?[2]f32 {
    if (self.cursor_locked and !self.screens.wantsCursor()) return null;
    const x = snapshot.axis(input_map.mouse_x_axis);
    const y = snapshot.axis(input_map.mouse_y_axis);
    if (snapshot.axis(input_map.mouse_inside_axis) > 0 or x != 0 or y != 0) return .{ x, y };
    return null;
}

fn windowUnder(self: *Session) ?*ui.Instance {
    return pointedAt(self, self.screen_state.hands.pointer orelse return null);
}

/// **The screen the pointer works**: the one it holds something of, else the
/// topmost one it is on. A menu that captures the input is everywhere in the
/// window, so nothing under it is pointed at; the keyboard a pad types with is only
/// where its keys are.
pub fn pointedAt(self: *Session, at: [2]f32) ?*ui.Instance {
    const shown = self.screens.shown();
    for (shown) |instance| {
        if (instance.takesPointer() and instance.view.hold.kind != .none) return instance;
    }
    // A list that is open has the pointer wherever it is: a press beside it closes it.
    if (self.screens.popupIn()) |instance| return instance;
    // So has a tooltip that is pinned where it stands, over whatever window.
    if (self.screens.pinnedIn()) |instance| {
        const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch &.{};
        if (ui.interact.isOverAll(nodes, at)) return instance;
    }
    var index = shown.len;
    while (index > 0) {
        index -= 1;
        const instance = shown[index];
        if (instance.captures_input and instance.keyboard == null) return instance;
        if (!instance.takesPointer()) continue;
        const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch continue;
        if (ui.interact.isOver(nodes, at)) return instance;
    }
    return null;
}

test {
    _ = @import("hands_ops_tests.zig");
    _ = @import("tip_ops_tests.zig");
    _ = @import("menu_ops_tests.zig");
    _ = @import("window_turn_tests.zig");
}
