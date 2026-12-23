//! **Each controller is a player** (docs/PROJECT_FORMAT.md → "Gamepads"): which
//! controller drives which of the people at this machine.
//!
//! A game has one local player until it says otherwise (`"input": {
//! "local_players": 2 }` in project.json, `zigame.input.local_players(2)` from a
//! title screen), and then every controller is player 1, as it always was. With
//! more, **the keyboard and the mouse are player 1** and the controllers are
//! dealt:
//!
//! - enough for everyone (two pads, two players): the first is player 1, the
//!   second player 2, and a spare one drives nobody;
//! - fewer (one pad, two players): they are players 2, 3 …, against the keyboard.
//!
//! They are dealt again while nobody has touched one; after that a newcomer
//! takes the place of a controller that left, else the first player from 2 that
//! has none, else player 1. **One that comes back drives who it drove**: it is
//! known by what stays the same when it is plugged in again (`DeviceId.key`).
//!
//! **Or people pick** (`join.zig`): a person's Play of such a game begins
//! on the join screen, where each device's first press — the keyboard's
//! included — takes the next free seat (`joining`, `keyboard`). The host ends
//! its frame with `Frame.finish`, which sends the keys to the keyboard's seat
//! and keeps the pointer player 1's. The deal above is what a game that turns
//! the screen off, a play test and a headless run get.
//!
//! **Or people join as the game runs** (`input.drop_in`, `join.zig`): it begins
//! with player 1 alone, on whatever is touched first, and every other device
//! takes a free place with a press.
//!
//! Pure (no SDL, core tier): a host says which devices it has (`sync`, over the
//! same `haptics.Device` rumble goes to) and what each is doing (`deliver`);
//! this file says whose that is. What the game may ask — the rows — is input
//! like any other: it is recorded (`Recorded`), so a replay of two people at two
//! pads plays the same with none attached.
const std = @import("std");
const input = @import("../scripting/input.zig");
const input_map = @import("input_map.zig");
const action_map = @import("action_map.zig");
const haptics = @import("haptics.zig");
const join = @import("join.zig");

const HostInput = input_map.HostInput;
const KeyFeed = input_map.KeyFeed;

/// Controllers a game may hold at once (the highest number a rumble names).
pub const max_controllers: usize = haptics.max_pad;
/// The most players one machine may have.
pub const max_players: u8 = action_map.max_local_players;
/// The longest controller name kept: a replay row's, so the game reads the same
/// name live and replayed.
pub const max_name_len: usize = input.max_name_len;
/// Who holds a seat: the device (0 the keyboard) and its name (`join.zig`).
pub const Holder = join.Holder;
/// A stick pushed less than this does not count as a person's hand on it.
const rest_threshold: f32 = 0.5;

/// One controller, in the order they were first seen; the first is number 1.
pub const Controller = struct {
    name_buffer: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    /// The player it drives, from 1; 0 is nobody (a spare one).
    player: u8 = 0,
    /// False once it has been unplugged: the row waits for it to come back.
    connected: bool = false,
    /// It changed hands with something held: what it reports reaches nobody
    /// until everything on it has been let go, so the A that chose "Two
    /// players" is not also the second player's first press.
    waiting: bool = false,
    /// **The one its player used last**, of all that drive them: the one they
    /// miss when it goes (`ops/lost_pad_ops.zig`). A host knows it from what
    /// each reports, a replay from the row of the one that left.
    in_use: bool = false,
    /// The host's handle on it; nothing the game reads.
    id: haptics.DeviceId = .{},
    /// What it held on the join screen's last frame (`join.zig`).
    join_held: join.Held = .{},

    pub fn name(self: *const Controller) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    fn setName(self: *Controller, text: []const u8) void {
        var length = @min(text.len, max_name_len);
        // Never half of a letter: the name goes to Lua, JSON and the screen.
        while (length > 0 and length < text.len and text[length] & 0xC0 == 0x80) length -= 1;
        self.name_buffer = @splat(0);
        @memcpy(self.name_buffer[0..length], text[0..length]);
        self.name_len = @intCast(length);
    }

    /// Whether the game would read the same of both.
    fn same(a: *const Controller, b: *const Controller) bool {
        return a.player == b.player and a.connected == b.connected and std.mem.eql(u8, a.name(), b.name());
    }
};

/// **The controllers and whose each is.** One per `Session`.
pub const Controllers = struct {
    /// How many people play at this machine (`local_players`).
    players: u8 = 1,
    rows: [max_controllers]Controller = @splat(.{}),
    count: usize = 0,
    /// Somebody has pressed something (or the game moved one) since they were
    /// dealt, so a newcomer no longer deals them again.
    used: bool = false,
    /// **Whom the keyboard drives** — its keys, and in the browser the touch
    /// controls: player 1 unless the join screen seated it elsewhere; 0 is
    /// nobody. The pointer stays player 1's wherever the keys go.
    keyboard: u8 = 1,
    /// **The join screen is up** (`join.zig`): each device's first press
    /// takes a seat, and nothing reaches a player.
    joining: bool = false,
    /// How many seats must be taken before Start ends the join screen.
    minimum: u8 = 1,
    /// **People hold the controllers in this run** (a person's Play in a
    /// window, `join_ops.beginPlay`): a game that becomes two players then
    /// puts the join screen up on its own. Recorded, so a replay of the run
    /// does the same on the same step.
    people: bool = false,
    /// **A recording is being played**: the controllers are the ones its rows
    /// name, and what is plugged in here has no say in it (`sync`).
    recorded: bool = false,
    /// The keyboard changed hands with something held (`Controller.waiting`).
    keyboard_waiting: bool = false,
    /// What the keyboard held on the join screen's last frame.
    keyboard_held: join.Held = .{},
    /// **The keyboard is split into hands** (`input.keyboard_hands`, `join.zig`):
    /// set as a join screen comes up in a game that names hands, until the
    /// seats are dealt again. Then `keyboard` is 0 and each hand has its own.
    split: bool = false,
    /// The seat each hand holds (0 none), in `input.keyboard_hands` order.
    hands: [action_map.max_hands]u8 = @splat(0),
    /// What each hand held on the join screen's last frame.
    hand_held: [action_map.max_hands]join.Held = @splat(.{}),
    /// A hand took a place as the game runs, with that key still down.
    hand_waiting: [action_map.max_hands]bool = @splat(false),
    /// The last deal left the places to a press (`join.dropsIn`).
    by_press: bool = false,
    /// The join screen went with nobody seated (Back): the session tells the
    /// game (`join_cancelled`) and clears it.
    cancelled: bool = false,
    /// **The input map the join screen reads** its `ui_join_start` and
    /// `ui_join_leave` from, so a game rebinds them like any action: the
    /// session's own (`Session.open` points it there), else the defaults.
    bindings: *const action_map.ActionMap = &action_map.builtin_map,

    pub const openJoin = join.open;
    pub const endJoin = join.end;
    pub const endJoinForMatch = join.endForMatch;
    pub const holder = join.holder;
    pub const handAt = join.handAt;
    pub const putHand = join.putHand;
    pub const taken = join.taken;
    pub const pressJoin = join.press;
    pub const finish = join.finish;
    pub const dropsIn = join.dropsIn;
    pub const vacate = join.vacate;

    /// Whether the keyboard's keys go straight into player 1's set, as they
    /// always did: no join screen, no seat elsewhere, nothing held over.
    pub fn keyboardHoldsFirst(self: *const Controllers) bool {
        return self.keyboard == 1 and !self.keyboard_waiting and !self.joining;
    }

    pub fn slice(self: *const Controllers) []const Controller {
        return self.rows[0..self.count];
    }

    /// Say how many people play here. A new number deals the controllers.
    pub fn setPlayers(self: *Controllers, players: u8) void {
        const wanted = std.math.clamp(players, 1, max_players);
        if (wanted == self.players) return;
        self.players = wanted;
        self.deal();
    }

    /// Give controller `number` (from 1) to `player` (0: nobody). False when
    /// there is no such controller or no such player here.
    pub fn move(self: *Controllers, number: usize, player: u8) bool {
        if (number < 1 or number > self.count or player > self.players) return false;
        if (self.players == 1 and player != 1) return false;
        self.used = true;
        give(&self.rows[number - 1], player);
        return true;
    }

    /// **The host's devices, as they are now**: one that has gone is kept as a
    /// row that left, a new one is seated. Nothing while a recording plays.
    pub fn sync(self: *Controllers, device: haptics.Device) void {
        if (self.recorded) return;
        const total = @min(device.count(), max_controllers);
        for (self.rows[0..self.count]) |*row| {
            // Handle 0 is a play test's or a replay's: no host has it to lose.
            if (!row.connected or row.id.handle == 0) continue;
            for (0..total) |index| {
                if (device.id(index).handle == row.id.handle) break;
            } else self.leave(row);
        }
        for (0..total) |index| {
            const id = device.id(index);
            if (self.numberOf(id.handle) != null) continue;
            var buffer: [haptics.max_name_len + 1]u8 = undefined;
            _ = self.plugIn(id, device.name(index, &buffer));
        }
    }

    /// The number (from 1) of the connected controller the host knows by
    /// `handle`, or null.
    pub fn numberOf(self: *const Controllers, handle: u64) ?usize {
        if (handle == 0) return null;
        for (self.slice(), 1..) |*row, number| {
            if (row.connected and row.id.handle == handle) return number;
        }
        return null;
    }

    /// **A controller arrives.** The same one back (by `id.key`) is who it was;
    /// any other is seated. Its number, or null when there is no room.
    pub fn plugIn(self: *Controllers, id: haptics.DeviceId, name: []const u8) ?usize {
        if (id.key != 0) {
            for (self.rows[0..self.count], 1..) |*row, number| {
                if (row.connected or row.id.key != id.key) continue;
                row.connected = true;
                row.id = id;
                if (row.player == 0) self.seat(row);
                return number;
            }
        }
        const number = self.roomFor() orelse return null;
        const row = &self.rows[number - 1];
        row.* = .{ .connected = true, .id = id };
        row.setName(if (name.len == 0) "Controller" else name);
        self.seat(row);
        return number;
    }

    /// Controller `number` (from 1) leaves; its player waits for it.
    pub fn unplug(self: *Controllers, number: usize) bool {
        if (number < 1 or number > self.count) return false;
        self.leave(&self.rows[number - 1]);
        return true;
    }

    /// A controller goes. Its player waits for it, except on the join screen,
    /// where the seat it took is free again.
    fn leave(self: *Controllers, row: *Controller) void {
        row.connected = false;
        if (self.joining) row.player = 0;
    }

    /// Forget every controller no host has: a play test's, a replay's.
    /// The run ended: seats picked on a join screen (or one still up) are not
    /// the next run's, which starts dealt or on a join screen of its own.
    pub fn forgetJoin(self: *Controllers) void {
        if (self.joining or self.keyboard != 1 or self.keyboard_waiting or self.split or self.dropsIn()) self.deal();
    }

    pub fn forgetPretend(self: *Controllers) void {
        for (self.rows[0..self.count]) |*row| {
            if (row.id.handle == 0) row.* = .{};
        }
        while (self.count > 0 and self.rows[self.count - 1].id.handle == 0) self.count -= 1;
    }

    /// A row exactly as a replay recorded it. False when the number or the
    /// player is not one there can be.
    pub fn put(self: *Controllers, number: usize, name: []const u8, player: u8, connected: bool) bool {
        if (number < 1 or number > max_controllers or player > max_players) return false;
        self.count = @max(self.count, number);
        const row = &self.rows[number - 1];
        row.* = .{ .player = player, .connected = connected, .id = .{ .key = keyFor(name) } };
        row.setName(name);
        return true;
    }

    /// **One controller's frame, to the player it drives**: `first` is player
    /// 1's set (the keyboard's), `others` the rest. In a network match
    /// (`match`) every controller is the local player's, which is `first`.
    pub fn deliver(self: *Controllers, number: usize, pad: *const HostInput, first: *HostInput, others: *OtherPlayers, match: bool) void {
        if (number < 1 or number > self.count) return;
        const row = &self.rows[number - 1];
        if (match) return merge(first, pad);
        if (self.joining) return join.deliverPad(self, number, pad);
        const at_rest = isAtRest(pad);
        if (row.waiting) {
            if (!at_rest) return;
            row.waiting = false;
        }
        if (row.player == 0) {
            join.pressOutside(self, number, pad, at_rest);
            // The press that took a place is not the game's.
            if (row.waiting) return;
        }
        if (!at_rest) {
            self.used = true;
            self.takeUp(row);
        }
        // Player 1's set is the keyboard's too; when the keys go elsewhere,
        // `finish` sorts them apart.
        if (row.player == 1) return merge(if (self.keyboardHoldsFirst()) first else &others.first_pads, pad);
        if (others.heldBy(row.player)) |held| merge(held, pad);
    }

    /// `row` is the controller its player has in their hands now.
    pub fn takeUp(self: *Controllers, row: *Controller) void {
        if (row.in_use or row.player == 0) return;
        for (self.rows[0..self.count]) |*other| {
            if (other.player == row.player) other.in_use = false;
        }
        row.in_use = true;
    }

    /// **Send a rumble to the controllers it names** (`haptics.Rumble`): a
    /// player's, or the one numbered `pad`. One this table does not hold yet
    /// is player 1's, and numbered by its place. `local` is the network match's
    /// player here, whose every controller is; null outside a match.
    pub fn rumble(self: *const Controllers, device: haptics.Device, request: haptics.Rumble, local: ?u8) haptics.Delivery {
        return self.shake(device, request, local, &full);
    }

    /// How much of a rumble each player wants, 0 to 1, by their number; the
    /// first is for a controller nobody holds.
    pub const Shares = [max_players + 1]f32;
    pub const full: Shares = @splat(1);

    /// `rumble`, at each player's own share of it. A controller of somebody who
    /// wants none is left alone.
    pub fn shake(self: *const Controllers, device: haptics.Device, request: haptics.Rumble, local: ?u8, shares: *const Shares) haptics.Delivery {
        const connected = device.count();
        var out = haptics.Delivery{ .connected = @intCast(@min(connected, std.math.maxInt(u8))) };
        const motors = request.motors();
        const player = request.player orelse local orelse 1;
        for (0..connected) |index| {
            const row = self.numberOf(device.id(index).handle);
            const drives_player = local orelse if (row) |number| self.rows[number - 1].player else 1;
            const meant = if (request.pad) |pad| pad == row orelse index + 1 else player == drives_player;
            if (!meant) continue;
            // In a match the only settings here are the first row's.
            const share = if (local != null) shares[1] else if (drives_player < shares.len) shares[drives_player] else 1;
            if (share <= 0 and !request.isStop()) continue;
            if (device.rumbleAt(index, motors.scaled(share))) out.delivered += 1;
        }
        return out;
    }

    /// Whether a connected controller drives `player`.
    pub fn drives(self: *const Controllers, player: u8) bool {
        for (self.slice()) |*row| {
            if (row.connected and row.player == player) return true;
        }
        return false;
    }

    /// Deal every connected controller from the start (the file's header);
    /// the keyboard is whole again, and player 1's.
    pub fn deal(self: *Controllers) void {
        var connected: usize = 0;
        for (self.slice()) |*row| connected += @intFromBool(row.connected);
        var next: usize = if (self.players > 1 and connected < self.players) 2 else 1;
        const by_press = self.dropsIn();
        for (self.rows[0..self.count]) |*row| {
            if (self.players == 1) {
                give(row, 1);
            } else if (by_press or !row.connected or next > self.players) {
                give(row, 0);
            } else {
                give(row, @intCast(next));
                next += 1;
            }
        }
        self.used = false;
        self.keyboard = 1;
        self.joining = false;
        self.keyboard_waiting = false;
        self.split = false;
        self.hands = @splat(0);
        self.hand_waiting = @splat(false);
        self.by_press = by_press;
    }

    /// The project's settings were read again: a game that people now join as
    /// it runs, or no longer do, deals its places anew.
    pub fn dealIfChanged(self: *Controllers) void {
        if (self.by_press != self.dropsIn()) self.deal();
    }

    /// Give the controller that just arrived in `row` a player.
    fn seat(self: *Controllers, row: *Controller) void {
        if (self.joining) {
            // On the join screen a seat is taken by a press.
            row.player = 0;
        } else if (self.players == 1) {
            row.player = 1;
        } else if (self.dropsIn()) {
            // It takes over from one that left; any other place is a press's.
            give(row, self.placeLeft() orelse 0);
        } else if (!self.used) {
            self.deal();
        } else {
            give(row, self.freePlayer());
        }
    }

    /// The player whose controller left and who has no other, the lowest first;
    /// whoever asks takes their place, so the one that left is nobody's now.
    pub fn placeLeft(self: *Controllers) ?u8 {
        for (1..@as(usize, self.players) + 1) |index| {
            const player: u8 = @intCast(index);
            if (self.drives(player)) continue;
            for (self.rows[0..self.count]) |*row| {
                if (row.connected or row.player != player) continue;
                row.player = 0;
                return player;
            }
        }
        return null;
    }

    /// The player a newcomer drives, 0 when everybody has a controller. Taking
    /// the place of one that left, it keeps it.
    fn freePlayer(self: *Controllers) u8 {
        if (self.placeLeft()) |player| return player;
        for (2..@as(usize, self.players) + 1) |index| {
            if (!self.drives(@intCast(index)) and self.keyboard != index) return @intCast(index);
        }
        return if (self.drives(1)) 0 else 1;
    }

    /// A row for a newcomer: a new one, else one that left with nobody waiting
    /// for it, else any that left.
    fn roomFor(self: *Controllers) ?usize {
        if (self.count < max_controllers) {
            self.count += 1;
            return self.count;
        }
        for (self.slice(), 1..) |*row, number| {
            if (!row.connected and row.player == 0) return number;
        }
        for (self.slice(), 1..) |*row, number| {
            if (!row.connected) return number;
        }
        return null;
    }
};

/// `row` drives `player` from now on (0: nobody), once what is held on it has
/// been let go.
pub fn give(row: *Controller, player: u8) void {
    if (row.player == player) return;
    row.player = player;
    row.waiting = true;
    row.in_use = false;
}

/// What tells a controller that is only a name (a play test's) apart.
pub fn keyFor(name: []const u8) u64 {
    return std.hash.Wyhash.hash(1, name) | 1;
}

fn isAtRest(pad: *const HostInput) bool {
    if (pad.count != 0) return false;
    for (pad.axes[0..pad.axis_count]) |*axis| {
        if (@abs(axis.value) >= rest_threshold) return false;
    }
    return true;
}

fn merge(out: *HostInput, pad: *const HostInput) void {
    for (0..pad.count) |index| out.add(pad.get(index));
    for (pad.axes[0..pad.axis_count]) |*axis| out.setAxis(axis.slice(), axis.value);
}

/// **One host frame's controllers**, on their way to the players.
pub const Frame = struct {
    controllers: *Controllers,
    /// Player 1's set, the keyboard's.
    first: *HostInput,
    others: *OtherPlayers,
    /// In a network match every controller is the local player's.
    match: bool = false,

    /// What the device the host knows by `handle` is doing.
    pub fn deliver(self: Frame, handle: u64, pad: *const HostInput) void {
        const number = self.controllers.numberOf(handle) orelse return;
        self.controllers.deliver(number, pad, self.first, self.others, self.match);
    }

    /// **Last, once everything of the keyboard, the mouse and the touch
    /// controls is in `first`**: the keys to the seat the keyboard holds, or to
    /// the join screen (`join.finish`). Nothing to do in a game that never
    /// showed one.
    pub fn finish(self: Frame) void {
        self.controllers.finish(self.first, self.others, self.match);
    }
};

/// **What a host feeds players 2 and up**, beside the set it always fed player
/// 1: what each is holding this frame, and the feed that hands it over.
pub const OtherPlayers = struct {
    held: [max_players - 1]HostInput = @splat(.{}),
    feeds: [max_players - 1]KeyFeed = @splat(.{}),
    /// Player 1's controllers, kept apart from the keyboard's keys until
    /// `Frame.finish` while the keyboard does not hold seat 1.
    first_pads: HostInput = .{},

    /// Forget the frame (call before filling the next one).
    pub fn clear(self: *OtherPlayers) void {
        for (&self.held) |*held| held.clear();
        self.first_pads.clear();
    }

    /// What `player` (2 and up) is holding, or null for a player not here.
    pub fn heldBy(self: *OtherPlayers, player: u8) ?*HostInput {
        if (player < 2 or player > max_players) return null;
        return &self.held[player - 2];
    }

    /// Hand every player's frame to its own slot. `session` answers
    /// `playerInput(slot)` (`ops.Session`).
    pub fn apply(self: *OtherPlayers, session: anytype) void {
        for (&self.feeds, &self.held, 2..) |*feed, *held, slot| {
            if (session.playerInput(@intCast(slot))) |snapshot| feed.apply(snapshot, held);
        }
    }
};

/// **What a recording already holds** of this machine's players, so a held key
/// and a resting controller cost one row each (`harness.Replay.recordHostInput`).
pub const Recorded = struct {
    first: HostInput = .{},
    others: [max_players - 1]HostInput = @splat(.{}),
    controllers: Controllers = .{},

    /// Write what changed: the controllers and whose they are, then each
    /// player's input. `recording` is a `*harness.Replay`.
    pub fn note(
        self: *Recorded,
        recording: anytype,
        frame: u64,
        first: *const HostInput,
        others: *const OtherPlayers,
        controllers: *const Controllers,
    ) error{OutOfMemory}!void {
        if (controllers.people != self.controllers.people) {
            try recording.addInput(frame, .{
                .kind = .join,
                .name = join.people_row,
                .phase = if (controllers.people) .hold else .release,
            });
            self.controllers.people = controllers.people;
        }
        // The join screen first, so a replay empties the seats before the
        // rows below fill them.
        if (controllers.joining != self.controllers.joining) {
            try recording.addInput(frame, .{
                .kind = .join,
                .phase = if (controllers.joining) .hold else .release,
                .value = @floatFromInt(controllers.minimum),
            });
            self.controllers.joining = controllers.joining;
        }
        for (controllers.slice(), 1..) |*row, number| {
            const before = &self.controllers.rows[number - 1];
            // A row with no name is a place nobody has (`forgetPretend`).
            if (row.name_len == 0 or (number <= self.controllers.count and before.same(row))) continue;
            try recording.addInput(frame, .{
                .kind = .controller,
                .name = row.name(),
                .phase = if (row.connected) .hold else .release,
                .value = @floatFromInt(number),
                .player = row.player,
                // Only a game that waits for it asks which one was in hand.
                .in_use = row.in_use and !row.connected and controllers.bindings.pads.lost == .pause,
            });
            before.* = row.*;
            self.controllers.count = @max(self.controllers.count, number);
        }
        if (controllers.keyboard != self.controllers.keyboard) {
            try recording.addInput(frame, .{
                .kind = .controller,
                .name = join.keyboard_name,
                .phase = .hold,
                .value = @floatFromInt(join.keyboard_device),
                .player = controllers.keyboard,
            });
            self.controllers.keyboard = controllers.keyboard;
        }
        // Each hand of a split keyboard, by its prefix: a row like the
        // keyboard's (device 0), named `p1_` rather than `Keyboard`.
        for (controllers.hands[0..@min(controllers.bindings.hand_count, action_map.max_hands)], 0..) |seat, hand| {
            if (seat == self.controllers.hands[hand]) continue;
            try recording.addInput(frame, .{
                .kind = .controller,
                .name = controllers.bindings.handPrefix(hand),
                .phase = .hold,
                .value = @floatFromInt(join.keyboard_device),
                .player = seat,
            });
            self.controllers.hands[hand] = seat;
        }
        // A Stop (or a new game) forgets them all: so does the recording.
        if (controllers.count < self.controllers.count) self.controllers = controllers.*;
        try recording.recordHostInput(frame, 1, &self.first, first);
        for (&self.others, &others.held, 2..) |*before, *held, player| {
            try recording.recordHostInput(frame, @intCast(player), before, held);
        }
    }
};

test {
    _ = @import("local_players_tests.zig");
    _ = @import("join.zig");
}
