//! **The join screen's rules** (docs/PROJECT_FORMAT.md → "The join
//! screen"): before a local match, each person presses a button on their own
//! controller, or a key on the keyboard, and takes the next free seat.
//!
//! A device is a controller (its number in `Controllers`, from 1) or **the
//! keyboard** (`keyboard_device`, 0): the keys, the mouse's buttons and, in the
//! browser, the touch controls, which a host puts in player 1's set. While the
//! screen is up (`Controllers.joining`):
//!
//! - a device with no seat that presses **a join action** takes the lowest
//!   free one: by default the confirm buttons, A (Cross), Start, Enter, Space,
//!   a click (`action_map.default_join_actions`), never B or Esc; a game names
//!   its own (`input.join_actions`);
//! - one with a seat that presses **Start** (`ui_join_start`: Enter or a click
//!   on the keyboard) ends the screen when at least `minimum` seats are taken;
//! - one with a seat that presses **B** or **Back** (`ui_join_leave`: Escape
//!   on the keyboard) gives it up, and **Back with nobody seated** ends the
//!   screen as cancelled: the seats are dealt as if it never came up, at the
//!   project's own number of players, and the game hears `join_cancelled`;
//! - the screen ends by itself when every seat is taken.
//!
//! **One keyboard, several people** (`input.keyboard_hands`): a game splits
//! the keyboard into hands, each a device of its own whose keys are the ones
//! its prefixed actions bind (`p1_` WASD, `p2_` the arrows). A hand takes a
//! seat with its own key for a join action (`p1_light`: F), its keys then go
//! to that seat, and a key no hand owns (Esc, Enter) to the lowest seat a hand
//! holds. Only on the screen: a game dealt its seats keeps the keyboard whole.
//!
//! **Joining as the game runs** (`input.drop_in`, a game for two or more):
//! there is no screen. The game begins with player 1 alone, and player 1 is
//! whoever touches something first: the keyboard, or the controller whose first
//! touch it is. Every other device joins with a join action, in the place of a
//! controller that left, else in the lowest free one, and gives its place up
//! when the game says so (`vacate`). A click joins nobody: the pointer is
//! player 1's. In a game that waits for a lost controller
//! (`input.lost_controller`) a device nobody holds takes that one's place the
//! same way, and no other.
//!
//! Start, leave and joining are actions of the game's input map, so
//! `project.json` rebinds them (`Controllers.bindings`); a rebound key is then
//! only a press.
//!
//! Only a new press counts: what was held when the screen came up has to be let
//! go first, and nothing anybody presses reaches a player until the screen is
//! gone and they have let go. The seats are rows of the table, so what is
//! recorded of them (`local_players.Recorded`) plays back without a device.
//!
//! Pure (no SDL, core tier). The session decides when the screen comes up and
//! draws it (`ops/join_ops.zig`).
const std = @import("std");
const local_players = @import("local_players.zig");
const input_map = @import("input_map.zig");
const action_map = @import("action_map.zig");

const HostInput = input_map.HostInput;
const Controllers = local_players.Controllers;
const OtherPlayers = local_players.OtherPlayers;

/// The keyboard and the mouse (and a phone's touch controls) as a device.
pub const keyboard_device: usize = 0;
/// The keyboard's name on the screen, in a recording and to a script.
pub const keyboard_name = "Keyboard";
/// A `join` row's name that says people hold the controllers in this run
/// (`Controllers.people`) rather than putting the screen up.
pub const people_row = "people";

/// What is down on one device, as the join screen reads it.
pub const Held = packed struct(u8) {
    /// One of the game's join actions (A, Start, Enter, Space or a click by
    /// default; a hand's own key for one): takes a seat.
    join: bool = false,
    /// Start (Enter on the keyboard, or a click).
    start: bool = false,
    /// B or Back (Escape on the keyboard).
    leave: bool = false,
    _padding: u5 = 0,

    /// Everything, so each has to be let go before it counts.
    pub const all: Held = .{ .join = true, .start = true, .leave = true };
};

/// A device on the screen: the whole keyboard, a controller (its number, from
/// 1) or one hand of a split keyboard (its place in `input.keyboard_hands`).
const Device = union(enum) {
    keyboard,
    pad: usize,
    hand: usize,
};

/// A stick pushed less than this is a hand resting on it, not a press.
const rest_threshold: f32 = 0.5;

/// **The two actions the screen reads** (`action_map.defaults`), from the
/// game's own input map (`Controllers.bindings`), so `project.json` rebinds
/// them: Start, Enter or a click plays; B, Back, Escape or Backspace gives the
/// seat back.
pub const start_action = "ui_join_start";
pub const leave_action = "ui_join_leave";

/// The pointer's names: player 1's wherever the keys go, because the menus
/// read the pointer there (`ops/screen_ops.zig`, `MenuInput`).
const pointer_axes = [_][]const u8{ input_map.mouse_x_axis, input_map.mouse_y_axis, input_map.mouse_inside_axis, input_map.mouse_wheel_axis, "mousedx", "mousedy" };
/// Of those, where it is: all that reaches player 1 while the screen is up.
const position_axes = [_][]const u8{ input_map.mouse_x_axis, input_map.mouse_y_axis, input_map.mouse_inside_axis };

/// **Put the screen up**: every seat empty, `minimum` of them needed before
/// Start ends it (1 at least, never more than there are seats).
pub fn open(self: *Controllers, minimum: u8) void {
    self.joining = true;
    self.cancelled = false;
    self.minimum = std.math.clamp(minimum, 1, self.players);
    // A newcomer is seated by a press now, never by dealing them again.
    self.used = true;
    self.keyboard = 0;
    self.keyboard_held = Held.all;
    self.keyboard_waiting = false;
    // A game with keyboard hands seats each hand on its own.
    self.split = self.bindings.hand_count > 0;
    self.hands = @splat(0);
    self.hand_held = @splat(Held.all);
    for (self.rows[0..self.count]) |*row| {
        row.player = 0;
        row.join_held = Held.all;
        row.waiting = false;
    }
}

/// **Take the screen down**: the seats stay as they were taken, and what is
/// held as it goes reaches nobody until it is let go. Gone with nobody seated
/// (Back, or closed so) it was **cancelled**: the project's own number of
/// players, dealt as if it never came up, so a game that hears nothing still
/// plays, and one that listens for `join_cancelled` goes back to its title.
pub fn end(self: *Controllers) void {
    close(self, true);
}

/// Take the screen down as a network match starts: its players are its
/// peers, so the seats stay as they are and nothing is cancelled.
pub fn endForMatch(self: *Controllers) void {
    close(self, false);
}

fn close(self: *Controllers, cancel_if_empty: bool) void {
    if (!self.joining) return;
    self.joining = false;
    if (cancel_if_empty and taken(self) == 0) {
        self.cancelled = true;
        self.players = std.math.clamp(self.bindings.local_players, 1, local_players.max_players);
        // Dealt as at Play, so a controller plugged in now is dealt too.
        self.deal();
    } else self.used = true;
    self.keyboard_waiting = true;
    for (self.rows[0..self.count]) |*row| row.waiting = true;
}

/// Who holds one seat: a device, and its name.
pub const Holder = struct {
    /// `keyboard_device` (0), or the controller's number.
    device: usize,
    /// The controller's, "Keyboard", or a hand's ("Left hand").
    name: []const u8,
    /// A hand of the keyboard, from 1 (its place in `input.keyboard_hands`);
    /// 0 for a controller or the whole keyboard.
    hand: u8 = 0,
};

/// Who holds seat `player` (from 1), or null for an empty one. A controller
/// before the keyboard when both drive it (a game that deals its seats).
pub fn holder(self: *const Controllers, player: u8) ?Holder {
    if (player == 0) return null;
    for (self.slice(), 1..) |*row, number| {
        if (row.connected and row.player == player) return .{ .device = number, .name = row.name() };
    }
    if (handAt(self, player)) |hand| {
        return .{ .device = keyboard_device, .name = self.bindings.handName(hand), .hand = @intCast(hand + 1) };
    }
    if (self.keyboard == player) return .{ .device = keyboard_device, .name = keyboard_name };
    return null;
}

/// The hand of the keyboard (from 0) that holds seat `player`, or null.
pub fn handAt(self: *const Controllers, player: u8) ?usize {
    if (!self.split or player == 0) return null;
    for (self.hands[0..handCount(self)], 0..) |seat, hand| {
        if (seat == player) return hand;
    }
    return null;
}

fn handCount(self: *const Controllers) usize {
    return @min(self.bindings.hand_count, action_map.max_hands);
}

/// A replay's hand row (`local_players.Recorded`): the hand whose prefix is
/// `prefix` holds seat `player`. False for a prefix the map has not.
pub fn putHand(self: *Controllers, prefix: []const u8, player: u8) bool {
    if (player > self.players) return false;
    for (0..handCount(self)) |hand| {
        if (!std.ascii.eqlIgnoreCase(self.bindings.handPrefix(hand), prefix)) continue;
        self.hands[hand] = player;
        if (player != 0) self.split = true;
        return true;
    }
    return false;
}

/// How many seats are taken.
pub fn taken(self: *const Controllers) u8 {
    var count: u8 = 0;
    for (1..@as(usize, self.players) + 1) |player| count += @intFromBool(holder(self, @intCast(player)) != null);
    return count;
}

/// The lowest empty seat, or null when all are taken.
fn freeSeat(self: *const Controllers) ?u8 {
    for (1..@as(usize, self.players) + 1) |player| {
        if (holder(self, @intCast(player)) == null) return @intCast(player);
    }
    return null;
}

fn seatOf(self: *const Controllers, device: Device) u8 {
    return switch (device) {
        .keyboard => self.keyboard,
        .pad => |number| self.rows[number - 1].player,
        .hand => |hand| self.hands[hand],
    };
}

fn setSeat(self: *Controllers, device: Device, player: u8) void {
    switch (device) {
        .keyboard => self.keyboard = player,
        .pad => |number| {
            self.rows[number - 1].player = player;
            // Whoever pressed it has it in their hands.
            self.rows[number - 1].in_use = player != 0;
        },
        .hand => |hand| self.hands[hand] = player,
    }
}

/// **One frame of one device on the screen**: `now` is what it holds, `held`
/// what it held the frame before. `nobody` is whether nobody was seated as the
/// device's frame began: the hands of one keyboard share its Esc, and the Esc
/// that gave the last hand's seat back is not also a Back out of the screen.
fn act(self: *Controllers, device: Device, now: Held, held: *Held, nobody: bool) void {
    const before = held.*;
    held.* = now;
    if (!self.joining) return;
    const seat = seatOf(self, device);
    if (seat == 0) {
        if (now.join and !before.join) {
            const player = freeSeat(self) orelse return;
            setSeat(self, device, player);
            if (taken(self) == self.players) end(self);
        } else if (now.leave and !before.leave and nobody and taken(self) == 0) {
            // Back with nobody seated: back out of the screen.
            end(self);
        }
        return;
    }
    if (now.start and !before.start) {
        if (taken(self) >= self.minimum) end(self);
        return;
    }
    if (now.leave and !before.leave) setSeat(self, device, 0);
}

/// What controller `number` (from 1) does this frame, while the screen is up
/// (`Controllers.deliver`).
pub fn deliverPad(self: *Controllers, number: usize, pad: *const HostInput) void {
    const row = &self.rows[number - 1];
    act(self, .{ .pad = number }, readPad(self, pad), &row.join_held, taken(self) == 0);
}

// ─── As the game runs ───────────────────────────────────────────────────────

/// Whether people join as the game runs (`input.drop_in`): only a game for two
/// or more has a place to take.
pub fn dropsIn(self: *const Controllers) bool {
    return self.bindings.pads.drop_in and self.players > 1;
}

/// Whether a press takes the place of a controller that left.
fn takesOver(self: *const Controllers) bool {
    return self.players > 1 and (self.bindings.pads.drop_in or self.bindings.pads.lost == .pause);
}

/// The place a device that was pressed takes: a controller's that left, else
/// in a game people join as it runs the lowest nobody has.
fn openPlace(self: *Controllers) ?u8 {
    if (!takesOver(self)) return null;
    return self.placeLeft() orelse if (dropsIn(self)) freeSeat(self) else null;
}

/// **What controller `number`, which nobody holds, does while the game runs**
/// (`Controllers.deliver`): the first touch of all makes it player 1's, and a
/// join action takes a place.
pub fn pressOutside(self: *Controllers, number: usize, pad: *const HostInput, at_rest: bool) void {
    if (at_rest) return;
    const row = &self.rows[number - 1];
    if (dropsIn(self) and !self.used) {
        // Nobody has touched anything yet, so the keyboard is not in anybody's
        // hands either. This press is the game's already: it has begun with it.
        self.keyboard = 0;
        self.used = true;
        row.player = 1;
        return;
    }
    if (!holdsJoin(self, pad, .pad)) return;
    take(self, row);
}

fn take(self: *Controllers, row: *local_players.Controller) void {
    const player = openPlace(self) orelse return;
    local_players.give(row, player);
    row.in_use = true;
    self.used = true;
}

/// The same of the keyboard's keys, when it (or a hand of it) is nobody's.
fn keyboardOutside(self: *Controllers, keys: *const HostInput) void {
    if (!takesOver(self)) return;
    var typed = HostInput{};
    for (0..keys.count) |index| {
        if (!isMouseButton(keys.get(index))) typed.add(keys.get(index));
    }
    if (typed.count == 0) return;
    if (self.split) {
        for (0..handCount(self)) |hand| {
            if (self.hands[hand] != 0 or !readHand(self, &typed, hand).join) continue;
            self.hands[hand] = openPlace(self) orelse return;
            self.hand_waiting[hand] = true;
        }
        return;
    }
    if (self.keyboard != 0 or !holdsJoin(self, &typed, .keyboard)) return;
    self.keyboard = openPlace(self) orelse return;
    // The key that took the place is not the game's.
    self.keyboard_waiting = true;
}

/// **Player `player` leaves** (`zigame.input.leave`): what drove them is
/// nobody's until it is pressed again. False when nobody was there.
pub fn vacate(self: *Controllers, player: u8) bool {
    if (player == 0 or player > self.players or self.players == 1) return false;
    const was_there = holder(self, player) != null;
    for (self.rows[0..self.count]) |*row| {
        if (row.player == player) local_players.give(row, 0);
    }
    if (handAt(self, player)) |hand| self.hands[hand] = 0;
    if (self.keyboard == player) {
        self.keyboard = 0;
        self.keyboard_waiting = true;
    }
    self.used = true;
    return was_there;
}

/// `press`, with no join screen up: a device nobody holds presses `button`.
fn pressInPlay(self: *Controllers, device: usize, button: []const u8) bool {
    if (!takesOver(self)) return false;
    var input = HostInput{};
    if (device == keyboard_device) {
        if (self.keyboardHoldsFirst() and dropsIn(self) and !self.used) {
            // The first touch of all: it was player 1's, and stays so.
            self.used = true;
            return true;
        }
        input.add(if (button.len != 0) button else (if (self.split) nextHandKey(self) else null) orelse "Space");
        const before = .{ self.keyboard, self.hands };
        // It stands for a key let go before and after.
        keyboardOutside(self, &input);
        self.keyboard_waiting = false;
        self.hand_waiting = @splat(false);
        return self.keyboard != before[0] or !std.mem.eql(u8, &self.hands, &before[1]);
    }
    if (device > self.count or !self.rows[device - 1].connected) return false;
    const row = &self.rows[device - 1];
    if (row.player != 0) return false;
    input.add(if (button.len != 0) button else "south");
    pressOutside(self, device, &input, false);
    row.waiting = false;
    return row.player != 0;
}

/// **Press `button` once on `device`** (0 the keyboard, else a controller's
/// number), as a person would: a play test's `t.join_press`, the
/// `controllers` op. False when there is no such device, or no join screen is
/// up and the press takes no place in the running game.
pub fn press(self: *Controllers, device: usize, button: []const u8) bool {
    if (!self.joining) return pressInPlay(self, device, button);
    var input = HostInput{};
    if (device == keyboard_device and self.split) {
        // A split keyboard: the key says whose hand; left out, the next hand
        // with no seat presses its own join key.
        input.add(if (button.len != 0) button else nextHandKey(self) orelse "Space");
        const nobody = taken(self) == 0;
        for (0..handCount(self)) |hand| {
            self.hand_held[hand] = .{};
            act(self, .{ .hand = hand }, readHand(self, &input, hand), &self.hand_held[hand], nobody);
            self.hand_held[hand] = .{};
        }
        return true;
    }
    input.add(if (button.len != 0) button else if (device == keyboard_device) "Space" else "south");
    if (device == keyboard_device) {
        self.keyboard_held = .{};
        act(self, .keyboard, readKeyboard(self, &input), &self.keyboard_held, taken(self) == 0);
        self.keyboard_held = .{};
        return true;
    }
    if (device > self.count or !self.rows[device - 1].connected) return false;
    const row = &self.rows[device - 1];
    row.join_held = .{};
    act(self, .{ .pad = device }, readPad(self, &input), &row.join_held, taken(self) == 0);
    row.join_held = .{};
    return true;
}

/// The join key of the first hand with no seat.
fn nextHandKey(self: *const Controllers) ?[]const u8 {
    for (0..handCount(self)) |hand| {
        if (self.hands[hand] == 0) return self.bindings.handJoinKey(hand);
    }
    return null;
}

/// **The keyboard's turn, after every controller** (`Frame.finish`): `first`
/// holds what the host put in player 1's set — the keys, the mouse, the touch
/// controls, and player 1's controllers when the keyboard holds that seat.
/// Moves the keys to the keyboard's own seat, or reads them as presses on the
/// screen; the pointer stays player 1's.
pub fn finish(self: *Controllers, first: *HostInput, others: *OtherPlayers, match: bool) void {
    if (match) return;
    if (self.keyboardHoldsFirst()) {
        // The first thing anybody touched is the keyboard: player 1's from now
        // on, so a controller is somebody else's.
        if (!self.used and dropsIn(self) and !keyboardAtRest(first)) self.used = true;
        return;
    }
    const keys = first.*;
    first.* = others.first_pads;
    others.first_pads.clear();
    if (self.joining or self.keyboard_waiting) {
        copyAxes(first, &keys, &position_axes);
        if (self.joining and self.split) {
            const nobody = taken(self) == 0;
            for (0..handCount(self)) |hand| act(self, .{ .hand = hand }, readHand(self, &keys, hand), &self.hand_held[hand], nobody);
            return;
        }
        if (self.joining) return act(self, .keyboard, readKeyboard(self, &keys), &self.keyboard_held, taken(self) == 0);
        if (!keyboardAtRest(&keys)) return;
        self.keyboard_waiting = false;
    }
    // The pointer is player 1's: its buttons and movement too.
    copyAxes(first, &keys, &pointer_axes);
    for (input_map.mouse_button_names) |name| {
        if (keys.contains(name)) first.add(name);
    }
    keyboardOutside(self, &keys);
    if (self.split) return routeHands(self, &keys, first, others);
    if (self.keyboard == 0 or self.keyboard_waiting) return;
    const target = if (self.keyboard == 1) first else others.heldBy(self.keyboard) orelse return;
    for (0..keys.count) |index| {
        const name = keys.get(index);
        if (!isMouseButton(name)) target.add(name);
    }
    for (keys.axes[0..keys.axis_count]) |*axis| {
        if (!isNamed(axis.slice(), &pointer_axes)) target.setAxis(axis.slice(), axis.value);
    }
}

/// **A split keyboard's keys, after the screen**: each hand's to the seat it
/// took, a key no hand owns (Esc, Enter, the touch controls) to the lowest
/// seat a hand holds; a hand with no seat drives nobody, and one that has just
/// taken a place as the game runs once its keys were let go.
fn routeHands(self: *Controllers, keys: *const HostInput, first: *HostInput, others: *OtherPlayers) void {
    var common: u8 = 0;
    for (self.hands[0..handCount(self)]) |seat| {
        if (seat != 0 and (common == 0 or seat < common)) common = seat;
    }
    var held: [action_map.max_hands]bool = @splat(false);
    for (0..keys.count) |index| {
        const name = keys.get(index);
        if (isMouseButton(name)) continue;
        const seat = if (self.bindings.keyOwner(name)) |hand| owned: {
            if (hand >= handCount(self)) break :owned 0;
            held[hand] = true;
            break :owned if (self.hand_waiting[hand]) 0 else self.hands[hand];
        } else common;
        if (seatInput(seat, first, others)) |target| target.add(name);
    }
    for (&self.hand_waiting, held) |*waiting, down| waiting.* = waiting.* and down;
    const target = seatInput(common, first, others) orelse return;
    for (keys.axes[0..keys.axis_count]) |*axis| {
        if (!isNamed(axis.slice(), &pointer_axes)) target.setAxis(axis.slice(), axis.value);
    }
}

fn seatInput(seat: u8, first: *HostInput, others: *OtherPlayers) ?*HostInput {
    return if (seat == 0) null else if (seat == 1) first else others.heldBy(seat);
}

fn readPad(self: *const Controllers, pad: *const HostInput) Held {
    return .{
        .join = holdsJoin(self, pad, .pad),
        .start = holdsAction(self, pad, start_action, .pad),
        .leave = holdsAction(self, pad, leave_action, .pad),
    };
}

fn readKeyboard(self: *const Controllers, keys: *const HostInput) Held {
    return .{
        .join = holdsJoin(self, keys, .keyboard),
        .start = holdsAction(self, keys, start_action, .keyboard),
        .leave = holdsAction(self, keys, leave_action, .keyboard),
    };
}

/// One hand of a split keyboard: a join action by its own keys or its
/// prefixed name (`p1_light`); Start and leave by its own keys or by a key no
/// hand owns (Esc is every hand's).
fn readHand(self: *const Controllers, keys: *const HostInput, hand: usize) Held {
    var buffer: [action_map.max_name_len * 2]u8 = undefined;
    var joins = false;
    for (0..self.bindings.joinActionCount()) |index| {
        const name = self.bindings.joinAction(index);
        if (handHolds(self, keys, hand, self.bindings.find(name), false)) joins = true;
        const prefixed = std.fmt.bufPrint(&buffer, "{s}{s}", .{ self.bindings.handPrefix(hand), name }) catch continue;
        if (handHolds(self, keys, hand, self.bindings.find(prefixed), false)) joins = true;
    }
    return .{
        .join = joins,
        .start = handHolds(self, keys, hand, actionNamed(self, start_action), true),
        .leave = handHolds(self, keys, hand, actionNamed(self, leave_action), true),
    };
}

/// Whether `hand` holds a key bound to `action`: one it owns, or (`shared`)
/// one no hand owns, or a mouse or touch button.
fn handHolds(self: *const Controllers, keys: *const HostInput, hand: usize, action: ?*const action_map.Action, shared: bool) bool {
    const found = action orelse return false;
    for (found.slice()) |*binding| {
        if (binding.sign < 0 or binding.source == .axis or !keys.contains(binding.main()) or !binding.heldOn(keys)) continue;
        if (binding.source != .key) {
            if (shared) return true;
            continue;
        }
        const owner = self.bindings.keyOwner(binding.main());
        if (owner == hand or (shared and owner == null)) return true;
    }
    return false;
}

fn actionNamed(self: *const Controllers, name: []const u8) ?*const action_map.Action {
    return self.bindings.find(name) orelse action_map.builtin_map.find(name);
}

/// Whether `device` holds any of the game's join actions.
fn holdsJoin(self: *const Controllers, device: *const HostInput, kind: DeviceKind) bool {
    for (0..self.bindings.joinActionCount()) |index| {
        if (holdsAction(self, device, self.bindings.joinAction(index), kind)) return true;
    }
    return false;
}

const DeviceKind = enum { pad, keyboard };

/// Whether `device` holds anything bound to the action called `name`: a
/// controller its buttons and sticks, the keyboard its keys, the mouse's
/// buttons and the touch controls (which a host reports by button names). A
/// map with no such action (a file that named 32 others) reads the default.
fn holdsAction(self: *const Controllers, device: *const HostInput, name: []const u8, kind: DeviceKind) bool {
    const action = self.bindings.find(name) orelse action_map.builtin_map.find(name) orelse return false;
    for (action.slice()) |*binding| {
        const bound = binding.main();
        if (!binding.heldOn(device)) continue;
        // An axis binding's sign is its own `-`; a key's or button's negative
        // one pushes an axis action's other end, which plays nothing here.
        if (binding.source == .axis) {
            const pushed = device.axis(bound) * @as(f32, @floatFromInt(binding.sign));
            if (kind == .pad and pushed >= rest_threshold) return true;
            continue;
        }
        if (binding.sign < 0) continue;
        if (binding.source == .button or kind == .keyboard) {
            if (device.contains(bound)) return true;
        }
    }
    return false;
}

/// Nothing held on the keyboard, the mouse's buttons or the touch controls; the
/// pointer may be anywhere.
fn keyboardAtRest(keys: *const HostInput) bool {
    if (keys.count != 0) return false;
    for (keys.axes[0..keys.axis_count]) |*axis| {
        if (!isNamed(axis.slice(), &pointer_axes) and @abs(axis.value) >= rest_threshold) return false;
    }
    return true;
}

fn isNamed(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}

fn isMouseButton(name: []const u8) bool {
    return isNamed(name, &input_map.mouse_button_names);
}

fn copyAxes(out: *HostInput, from: *const HostInput, names: []const []const u8) void {
    for (from.axes[0..from.axis_count]) |*axis| {
        if (isNamed(axis.slice(), names)) out.setAxis(axis.slice(), axis.value);
    }
}

test {
    _ = @import("join_tests.zig");
}
