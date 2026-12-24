//! The input the host feeds to scripts. No SDL here (the scripting layer is
//! headless and testable on its own): the host calls `setKey`/`setAxis` with SDL
//! key names as the frame's events arrive, and `ScriptRuntime.update` rolls the
//! frame at the end, which is what makes `pressed`/`released` edges work.
const std = @import("std");

/// Longest key or axis name kept (SDL's longest is well inside this).
pub const max_name_len: usize = 31;
/// Keys tracked at once; unknown keys past this are ignored (`error.TooManyKeys`).
pub const max_keys: usize = 96;
/// Notches the mouse's wheel turned since the last frame: more than 0 is away
/// from the person.
pub const wheel_axis = "MouseWheel";

/// Named axes tracked at once: the most a host has of its own
/// (`runtime/input_map.zig`), and an ordinary game's four.
pub const max_axes: usize = 18;
/// Named ACTIONS held in the snapshot's own table (the project's input map,
/// applied by the session once per stepped frame). A map of more lends the
/// snapshot rows for the rest (`lend`): a project declares as many actions as
/// it likes (docs/PROJECT_FORMAT.md -> "Input map").
pub const inline_actions: usize = 64;
/// **Player slots** a session has (docs/NETWORKING.md → "Players"): each slot
/// is its own `InputSnapshot` fed from the same input map, so two people at one
/// keyboard, two pads, or two machines on a network each have their own
/// `pressed`/`held`/`axis`. Slot 1 is `zigame.input`; the rest are
/// `zigame.input.player(n)`. Counted from 1, like a controller.
pub const max_players: u8 = 16;

/// One tracked key: its state this frame and at the end of the previous one.
pub const KeyState = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    len: u8 = 0,
    down: bool = false,
    was_down: bool = false,
    /// **An action a menu took.** Set when a screen that captures input was up
    /// while the action was down (`latchAction`): it then reads as UP until the
    /// raw input behind it is let go, so the press a menu consumed is never
    /// also the game's — the A that pressed Resume is not a jump on the next
    /// frame (docs/UI.md -> "Pausing and capturing"). A key a window over the
    /// running game took is latched the same way (`latchKey`), and keeps saying
    /// in `down` whether it is held.
    latched: bool = false,

    /// The key's name as the host set it.
    pub fn slice(self: *const KeyState) []const u8 {
        return self.name[0..self.len];
    }

    /// Whether the game sees the key down.
    fn reads(self: *const KeyState) bool {
        return self.down and !self.latched;
    }
};

/// One named axis (a `-1..1` value the host derives from keys or a stick).
pub const AxisState = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    len: u8 = 0,
    value: f32 = 0,
    /// What was set, also while `value` is something laid over it
    /// (`InputSnapshot.coverAxis`).
    own: f32 = 0,

    pub fn slice(self: *const AxisState) []const u8 {
        return self.name[0..self.len];
    }
};

/// Key and axis state for one frame. Names are compared case-insensitively, so
/// `down("space")` and `down("Space")` are the same key.
pub const InputSnapshot = struct {
    keys: [max_keys]KeyState = @splat(.{}),
    key_count: usize = 0,
    axes: [max_axes]AxisState = @splat(.{}),
    axis_count: usize = 0,
    /// **The game's own vocabulary**: the digital actions of the project's
    /// input map, with the same previous-frame state keys have — so
    /// `pressed("jump")` is the same mechanism as `pressed("Space")`.
    ///
    /// A table of its own rather than more keys, because an action and a key
    /// may share a name: the default map has an action called `right` and SDL
    /// has a key called `Right`, and one table would make each the other's
    /// answer. (An axis action DOES live in `axes` — an axis name and an
    /// action name never collide, and `zigame check` errors if a project makes
    /// them.)
    actions: [inline_actions]KeyState = @splat(.{}),
    action_count: usize = 0,
    /// **Rows past the tables above**, lent by the session for a map that
    /// needs them (`lend`, `ops/input_ops.zig` -> `InputRows`); empty for an
    /// ordinary game. The snapshot never frees them, and a COPY of a snapshot
    /// shares them: whoever keeps one across a write copies the rows too.
    more: Rows = .{},
    more_keys: usize = 0,
    more_axes: usize = 0,
    more_actions: usize = 0,

    /// Room a snapshot borrows past its own tables.
    pub const Rows = struct {
        keys: []KeyState = &.{},
        axes: []AxisState = &.{},
        actions: []KeyState = &.{},
    };

    pub const Error = error{
        /// More than `max_keys` distinct keys were reported in one session.
        TooManyKeys,
        /// More than `max_axes` distinct axes were reported in one session.
        TooManyAxes,
        /// More distinct actions were applied than the snapshot has rows for.
        TooManyActions,
        /// The name is longer than `max_name_len`.
        NameTooLong,
    };

    /// Set whether `name` is held. Call it as the host sees key events; the
    /// runtime derives `pressed`/`released` from the previous frame.
    pub fn setKey(self: *InputSnapshot, name: []const u8, down: bool) Error!void {
        const state = try self.ensureKey(name);
        state.down = down;
        if (!down) state.latched = false;
    }

    /// **Hand a key that is held to a screen** (docs/UI.md -> "Windows over a
    /// running game"): it reads as up from here on and stays up until it is let
    /// go, for everyone but `isHeld`. A key that is not down is left alone.
    pub fn latchKey(self: *InputSnapshot, name: []const u8) void {
        const state = self.findState(.keys, name) orelse return;
        if (state.down) state.latched = true;
    }

    /// Whether the key is down, whoever has it: what a screen reads.
    pub fn isHeld(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.find(name) orelse return false;
        return state.down;
    }

    /// Set whether a named ACTION is down. The session calls it once per
    /// stepped frame from the project's input map.
    pub fn setAction(self: *InputSnapshot, name: []const u8, down: bool) Error!void {
        press(try self.ensureAction(name), down);
    }

    /// **`setAction` for whoever writes a whole map's actions, always in one
    /// order**: `place` begins at 0 and is left behind this one's row, where
    /// the next one's is, so each is found at once however many there are. A
    /// name has one row, so where the search begins changes nothing else.
    pub fn setNextAction(self: *InputSnapshot, place: *usize, name: []const u8, down: bool) Error!void {
        const total = self.action_count + self.more_actions;
        var at = place.*;
        for (0..total) |_| {
            if (at >= total) at = 0;
            const state = if (at < self.action_count) &self.actions[at] else &self.more.actions[at - self.action_count];
            at += 1;
            if (!std.ascii.eqlIgnoreCase(state.slice(), name)) continue;
            place.* = at;
            return press(state, down);
        }
        // Its first frame: a row at the end.
        try self.setAction(name, down);
        place.* = total + 1;
    }

    fn press(state: *KeyState, down: bool) void {
        if (state.latched) {
            // Still held from the press a menu took: up until it is let go.
            if (!down) state.latched = false;
            state.down = false;
            return;
        }
        state.down = down;
    }

    /// **Hand this frame's press of an action to a menu.** The action reads as
    /// up now and, if it was down, stays up until the input behind it is
    /// released (`KeyState.latched`). The session calls it for every game
    /// action while a screen captures input; an action nobody applied yet is
    /// left alone.
    pub fn latchAction(self: *InputSnapshot, name: []const u8) void {
        const state = self.findState(.actions, name) orelse return;
        if (state.down) state.latched = true;
        state.down = false;
    }

    /// Whether the named action is down right now.
    pub fn actionDown(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.findAction(name) orelse return false;
        return state.down;
    }

    /// Whether the input behind the named action is down: also true while a menu or a
    /// film has it (`latchAction`).
    pub fn actionHeld(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.findAction(name) orelse return false;
        return state.down or state.latched;
    }

    /// Whether any key, button or action at all went down this frame.
    pub fn anyPressed(self: *const InputSnapshot) bool {
        const tables = [_][]const KeyState{
            self.keys[0..self.key_count],       self.more.keys[0..self.more_keys],
            self.actions[0..self.action_count], self.more.actions[0..self.more_actions],
        };
        for (tables) |table| for (table) |*state| if (state.down and !state.was_down) return true;
        return false;
    }

    /// Whether the named action went down this frame.
    pub fn actionPressed(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.findAction(name) orelse return false;
        return state.down and !state.was_down;
    }

    /// Whether the named action came up this frame.
    pub fn actionReleased(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.findAction(name) orelse return false;
        return !state.down and state.was_down;
    }

    /// Whether this snapshot knows an action by that name at all — which is how
    /// a caller tells "the action is up" from "there is no such action".
    pub fn hasAction(self: *const InputSnapshot, name: []const u8) bool {
        return self.findAction(name) != null;
    }

    /// Set a named axis value (conventionally -1..1).
    pub fn setAxis(self: *InputSnapshot, name: []const u8, value: f32) Error!void {
        if (name.len > max_name_len) return error.NameTooLong;
        if (self.findAxis(name)) |entry| {
            entry.value = value;
            entry.own = value;
            return;
        }
        const entry = if (self.axis_count < max_axes) taken: {
            self.axis_count += 1;
            break :taken &self.axes[self.axis_count - 1];
        } else if (self.more_axes < self.more.axes.len) taken: {
            self.more_axes += 1;
            break :taken &self.more.axes[self.more_axes - 1];
        } else return error.TooManyAxes;
        @memcpy(entry.name[0..name.len], name);
        entry.name[name.len] = 0;
        entry.len = @intCast(name.len);
        entry.value = value;
        entry.own = value;
    }

    /// **Lay `value` over an axis action for this frame**: `axis` reads it, and
    /// `ownAxis` still what the action's own buttons and sticks give. A menu
    /// lays a 0, a hand of a split keyboard what it lends.
    pub fn coverAxis(self: *InputSnapshot, name: []const u8, value: f32) void {
        if (self.findAxis(name)) |entry| entry.value = value;
    }

    /// What an axis was set to, whatever lies over it.
    pub fn ownAxis(self: *const InputSnapshot, name: []const u8) f32 {
        const entry = @constCast(self).findAxis(name) orelse return 0;
        return entry.own;
    }

    fn findAxis(self: *InputSnapshot, name: []const u8) ?*AxisState {
        for ([_][]AxisState{ self.axes[0..self.axis_count], self.more.axes[0..self.more_axes] }) |table| {
            for (table) |*entry| {
                if (std.ascii.eqlIgnoreCase(entry.slice(), name)) return entry;
            }
        }
        return null;
    }

    /// Whether the key is held right now.
    pub fn isDown(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.find(name) orelse return false;
        return state.reads();
    }

    /// Whether the key went down this frame.
    pub fn pressed(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.find(name) orelse return false;
        return state.reads() and !state.was_down;
    }

    /// Whether the key came up this frame.
    pub fn released(self: *const InputSnapshot, name: []const u8) bool {
        const state = self.find(name) orelse return false;
        return !state.reads() and state.was_down;
    }

    /// Every key and button this snapshot has heard of, held or not.
    pub fn keyRows(self: *const InputSnapshot) KeyRows {
        return .{ .tables = .{ self.keys[0..self.key_count], self.more.keys[0..self.more_keys] } };
    }

    pub const KeyRows = struct {
        tables: [2][]const KeyState,

        pub fn next(self: *KeyRows) ?*const KeyState {
            for (&self.tables) |*table| {
                if (table.len == 0) continue;
                const row = &table.*[0];
                table.* = table.*[1..];
                return row;
            }
            return null;
        }
    };

    /// The axis value, or 0 when the host never set it.
    pub fn axis(self: *const InputSnapshot, name: []const u8) f32 {
        const entry = @constCast(self).findAxis(name) orelse return 0;
        return entry.value;
    }

    /// End the frame: this frame's held state becomes the previous one, and what
    /// the wheel turned has been read (a host feeds it once for every step its
    /// frame owes, and two steps would turn it twice). The runtime calls it at the
    /// end of `update`; hosts never need to.
    pub fn endFrame(self: *InputSnapshot) void {
        if (self.findAxis(wheel_axis)) |turned| turned.value = 0;
        for (self.keys[0..self.key_count]) |*state| state.was_down = state.reads();
        for (self.more.keys[0..self.more_keys]) |*state| state.was_down = state.reads();
        for (self.actions[0..self.action_count]) |*state| state.was_down = state.down;
        for (self.more.actions[0..self.more_actions]) |*state| state.was_down = state.down;
    }

    /// **Keep what is held, forget that it was ever pressed.** Every key and
    /// action that is down in `before` is down again here, already held — so
    /// the host re-feeding it next frame is a hold, not a press. A scene load
    /// clears the snapshot (the scripts stop), and without this the click or
    /// the Enter that asked for the load — still held for the rest of a
    /// person's tap — was a fresh press on the new scene's first frame
    /// (docs/UI.md -> "Pausing and capturing"). An action a menu had latched
    /// stays latched. Axes are not carried: the host re-reports them.
    pub fn carryHeld(self: *InputSnapshot, before: *const InputSnapshot) void {
        // `before` may share this snapshot's lent rows (a copy taken before
        // a `clear`). That is safe: a carried row lands at its own place or
        // an earlier one, so every row is read before anything writes it.
        for ([_][]const KeyState{ before.keys[0..before.key_count], before.more.keys[0..before.more_keys] }) |table| {
            for (table) |*state| {
                if (!state.down) continue;
                const latched = state.latched;
                const kept = self.ensureKey(state.slice()) catch continue;
                kept.down = true;
                kept.latched = latched;
                kept.was_down = !latched;
            }
        }
        for ([_][]const KeyState{ before.actions[0..before.action_count], before.more.actions[0..before.more_actions] }) |table| {
            for (table) |*state| {
                if (!state.down and !state.latched) continue;
                const down, const latched = .{ state.down, state.latched };
                const kept = self.ensureAction(state.slice()) catch continue;
                kept.down = down;
                kept.was_down = true;
                kept.latched = latched;
            }
        }
    }

    /// **Borrow `rows` past the snapshot's own tables** (the session's, sized
    /// to its input map). What the rows hold stays: the session copies it
    /// over when it resizes them.
    pub fn lend(self: *InputSnapshot, rows: Rows) void {
        self.more = rows;
        self.more_keys = @min(self.more_keys, rows.keys.len);
        self.more_axes = @min(self.more_axes, rows.axes.len);
        self.more_actions = @min(self.more_actions, rows.actions.len);
    }

    /// Forget every key, axis and action (used when play stops).
    pub fn clear(self: *InputSnapshot) void {
        self.key_count = 0;
        self.axis_count = 0;
        self.action_count = 0;
        self.more_keys = 0;
        self.more_axes = 0;
        self.more_actions = 0;
    }

    const Table = enum { keys, actions };

    fn find(self: *const InputSnapshot, name: []const u8) ?*const KeyState {
        return @constCast(self).findState(.keys, name);
    }

    fn findAction(self: *const InputSnapshot, name: []const u8) ?*const KeyState {
        return @constCast(self).findState(.actions, name);
    }

    /// The row called `name` in one table: its own part, then the lent one.
    fn findState(self: *InputSnapshot, comptime table: Table, name: []const u8) ?*KeyState {
        const own, const lent = switch (table) {
            .keys => .{ self.keys[0..self.key_count], self.more.keys[0..self.more_keys] },
            .actions => .{ self.actions[0..self.action_count], self.more.actions[0..self.more_actions] },
        };
        for ([_][]KeyState{ own, lent }) |rows| {
            for (rows) |*state| {
                if (std.ascii.eqlIgnoreCase(state.slice(), name)) return state;
            }
        }
        return null;
    }

    fn ensureAction(self: *InputSnapshot, name: []const u8) Error!*KeyState {
        return try self.ensureState(.actions, name) orelse error.TooManyActions;
    }

    fn ensureKey(self: *InputSnapshot, name: []const u8) Error!*KeyState {
        return try self.ensureState(.keys, name) orelse error.TooManyKeys;
    }

    /// The row called `name`, taking a fresh one (the snapshot's own table
    /// first) when there is none; null when every row is taken.
    fn ensureState(self: *InputSnapshot, comptime table: Table, name: []const u8) error{NameTooLong}!?*KeyState {
        if (name.len > max_name_len) return error.NameTooLong;
        if (self.findState(table, name)) |found| return found;
        const own: []KeyState, const own_count: *usize, const lent: []KeyState, const lent_count: *usize = switch (table) {
            .keys => .{ &self.keys, &self.key_count, self.more.keys, &self.more_keys },
            .actions => .{ &self.actions, &self.action_count, self.more.actions, &self.more_actions },
        };
        const state = if (own_count.* < own.len) taken: {
            own_count.* += 1;
            break :taken &own[own_count.* - 1];
        } else if (lent_count.* < lent.len) taken: {
            lent_count.* += 1;
            break :taken &lent[lent_count.* - 1];
        } else return null;
        // Forwards, not `@memcpy`: `carryHeld` may hand in a name from the
        // very row it lands on.
        std.mem.copyForwards(u8, state.name[0..name.len], name);
        state.name[name.len] = 0;
        state.len = @intCast(name.len);
        state.down = false;
        state.was_down = false;
        state.latched = false;
        return state;
    }
};
