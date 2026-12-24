//! Injected input: what `inject_input` (op, CLI, MCP tool) and a replayed
//! `.replay` file put into the running game, and the one rule that makes the
//! agent's loop work —
//!
//! > **input is applied on the next stepped frame, not when it is injected.**
//!
//! So `inject_input` → `step(n)` → `events` / `get_state` composes: the press
//! lands on the first of the `n` frames, the game reacts inside them, and the
//! trace shows both. Injecting without stepping changes nothing yet, which is
//! what makes a recorded session reproducible.
//!
//! Nothing here allocates and nothing here knows about SDL: an injection is a
//! fixed-size row in a small table, and applying it writes into the same
//! `scripting.InputSnapshot` a real keyboard writes into (through the same
//! `runtime/input_map.zig` names and axes). A test, a replay and a human at the
//! keyboard therefore drive identical code.
const std = @import("std");
const input_snapshot = @import("../scripting/input.zig");
const input_map = @import("../runtime/input_map.zig");
const action_map = @import("../runtime/action_map.zig");

const InputSnapshot = input_snapshot.InputSnapshot;

/// What is being injected.
pub const Kind = enum {
    /// A raw key by its SDL name (`"Space"`, `"A"`, `"Left Shift"`).
    key,
    /// A named action from the project's input map (`"jump"`, `"right"`).
    action,
    /// The pointer position, in preview/window pixels.
    mouse_move,
    /// A mouse button (`"Mouse1"`, or `"1"`/`"left"`).
    mouse_button,
    /// A named analogue axis held at `value` (`"LeftX"`, `"Trigger"`).
    gamepad_axis,
    /// A gamepad button by name, treated exactly like a key.
    gamepad_button,
    /// What was typed or pasted, `name` the text itself: into the field that is
    /// typed in (docs/UI.md -> "Typing"). The session's, like `controller`.
    text,
    /// A controller came, went or changed hands: `value` is its number, `name`
    /// what it is called, `player` whose it is (`ops/controller_ops.zig`). The
    /// session's, never one player's injector's.
    controller,
    /// The join screen (`runtime/join.zig`): `hold` puts it up (`value`
    /// the seats it waits for), `release` takes it down, and `press` is device
    /// `value` (0 the keyboard, else a controller's number) pressing `name` on
    /// it. The session's, like `controller`.
    join,
    /// A named action itself, whatever its buttons, its trigger and its
    /// contexts: the game reads it as down (`"dodge"`). What a player's
    /// recording says of a button (docs/TESTING.md -> "Replays").
    action_state,
    /// A named axis action held at `value` (`"Horizontal"` at 0.5), the same way.
    action_axis,
};

/// How long the injection lasts.
pub const Phase = enum {
    /// Down for `frames` frames, then released automatically.
    press,
    /// Down until something releases it.
    hold,
    /// Up now.
    release,
};

/// One `inject_input` call.
pub const Request = struct {
    kind: Kind = .key,
    /// Key, action, button or axis name; ignored for `mouse_move`.
    name: []const u8 = "",
    phase: Phase = .press,
    /// Frames a `press` stays down (at least 1).
    frames: u32 = 1,
    /// Pointer position for `mouse_move` / `mouse_button`, in pixels.
    x: f32 = 0,
    y: f32 = 0,
    /// Axis value for `gamepad_axis`, conventionally -1 … 1.
    value: f32 = 0,
    /// **Which player slot** takes it, counted from 1 (docs/NETWORKING.md →
    /// "Players"). The injector itself is one slot's; the Session routes a
    /// request to the slot it names, and a `.replay` row carries it.
    player: u8 = 1,
    /// Of a `controller` that left: its player had it in their hands
    /// (`local_players.Controller.in_use`).
    in_use: bool = false,
};

/// Player slots a session has (the snapshot's own number).
pub const max_players: u8 = input_snapshot.max_players;

pub const Error = error{
    /// The name is not a known action / mouse button, or is empty.
    UnknownInput,
    /// More distinct inputs are held at once than the table has room for.
    TooManyInputs,
    /// The request names a player slot the session does not have (the
    /// Session's router answers it; one injector is one slot's).
    NoSuchPlayer,
};

/// Distinct keys and axes that may be held at once by injection.
pub const max_holds: usize = 24;
pub const max_axes: usize = input_snapshot.max_axes;
/// Longest key/axis name (the snapshot's limit).
pub const max_name_len: usize = input_snapshot.max_name_len;

const HoldState = enum { down, releasing };

const Hold = struct {
    name: [max_name_len]u8 = @splat(0),
    len: u8 = 0,
    state: HoldState = .down,
    /// Frames left before an automatic release; null holds until released.
    remaining: ?u32 = null,

    fn slice(self: *const Hold) []const u8 {
        return self.name[0..self.len];
    }

    /// One frame less to go; false once its release was written and it is done.
    fn endFrame(self: *Hold) bool {
        if (self.state == .releasing) return false;
        const left = self.remaining orelse return true;
        if (left <= 1) {
            self.state = .releasing;
            self.remaining = null;
        } else self.remaining = left - 1;
        return true;
    }
};

const Axis = struct {
    name: [max_name_len]u8 = @splat(0),
    len: u8 = 0,
    value: f32 = 0,

    fn slice(self: *const Axis) []const u8 {
        return self.name[0..self.len];
    }
};

/// Actions set by name at once without memory of their own. A recording may
/// set every action its map has (`InjectedInput.many`).
const inline_stated: usize = 32;

/// An action set by name, past its buttons.
const Stated = struct {
    hold: Hold = .{},
    /// An axis action's value; a button's is 1.
    value: f32 = 1,
    axis: bool = false,

    fn write(self: *const Stated, snapshot: *InputSnapshot, down: bool) void {
        const name = self.hold.slice();
        if (self.axis) snapshot.setAxis(name, if (down) self.value else 0) catch {} else snapshot.setAction(name, down) catch {};
    }
};

/// The pending injections of one player. Owned by `ops.Session`; a plain value
/// until more than `inline_stated` actions are set by name at once.
pub const InjectedInput = struct {
    /// The project's input map, borrowed from the session so injecting an
    /// ACTION means what the project says it means. Null uses the defaults,
    /// which is what a bare injector in a test has.
    map: ?*const action_map.ActionMap = null,
    holds: [max_holds]Hold = @splat(.{}),
    hold_count: usize = 0,
    axes: [max_axes]Axis = @splat(.{}),
    axis_count: usize = 0,
    stated: [inline_stated]Stated = @splat(.{}),
    stated_count: usize = 0,
    /// All of them, once there were more than `stated` holds: from
    /// `allocator`, which a session gives.
    many: []Stated = &.{},
    allocator: ?std.mem.Allocator = null,
    /// Pointer position, or null when nothing ever moved it.
    mouse: ?[2]f32 = null,
    /// Injections accepted since the last `clear` (diagnostics and tests).
    accepted: u64 = 0,

    /// Whoever gave it an `allocator` calls this.
    pub fn deinit(self: *InjectedInput) void {
        if (self.allocator) |allocator| allocator.free(self.many);
        self.many = &.{};
        self.stated_count = 0;
    }

    /// The map an injected action is resolved against.
    pub fn actionMap(self: *const InjectedInput) *const action_map.ActionMap {
        return self.map orelse &action_map.builtin_map;
    }

    /// The actions set by name.
    fn rows(self: *const InjectedInput) []Stated {
        const room: []const Stated = if (self.many.len != 0) self.many else &self.stated;
        return @constCast(room[0..self.stated_count]);
    }

    /// Room for one more of them: as many as the map has actions, and never
    /// fewer than `inline_stated`.
    fn makeRoom(self: *InjectedInput) error{TooManyInputs}!void {
        const room = if (self.many.len != 0) self.many.len else self.stated.len;
        if (self.stated_count < room) return;
        const most = @max(inline_stated, self.actionMap().count);
        const allocator = self.allocator orelse return error.TooManyInputs;
        if (room >= most) return error.TooManyInputs;
        const wider = allocator.alloc(Stated, @min(most, room * 2)) catch return error.TooManyInputs;
        @memcpy(wider[0..self.stated_count], self.rows());
        allocator.free(self.many);
        self.many = wider;
    }

    /// Queue one injection. It takes effect on the next stepped frame.
    pub fn submit(self: *InjectedInput, request: Request) Error!void {
        switch (request.kind) {
            .mouse_move => {
                self.mouse = .{ request.x, request.y };
                self.accepted += 1;
                return;
            },
            .gamepad_axis => {
                if (request.name.len == 0) return error.UnknownInput;
                try self.setAxis(request.name, if (request.phase == .release) 0 else request.value);
                self.accepted += 1;
                return;
            },
            .mouse_button => {
                if (request.x != 0 or request.y != 0) self.mouse = .{ request.x, request.y };
                const button = mouseButtonName(request.name) orelse return error.UnknownInput;
                try self.applyPhase(button, request);
            },
            .key, .gamepad_button => {
                if (request.name.len == 0 or request.name.len > max_name_len) return error.UnknownInput;
                try self.applyPhase(request.name, request);
            },
            .text, .controller, .join => return error.UnknownInput,
            .action_state => try self.state(request, false),
            .action_axis => try self.state(request, true),
            // Its buttons alone would not set off a hold, a second tap or a
            // combo: such an action is set itself, for the frames asked.
            .action => if (self.actionMap().takesTime(request.name)) {
                try self.state(request, false);
            } else {
                // Pressing an ACTION presses the raw inputs behind it, so a
                // recording survives a rebinding (docs/TESTING.md -> "Replays").
                var names: [action_map.max_bindings * 2][]const u8 = undefined;
                const bound = self.actionMap().pressNames(request.name, &names);
                if (bound.len == 0) return error.UnknownInput;
                for (bound) |key| try self.applyPhase(key, request);
            },
        }
        self.accepted += 1;
    }

    /// Write the held state into `snapshot`. The Session calls this immediately
    /// before each stepped frame, so `pressed()` is true inside that frame.
    pub fn apply(self: *InjectedInput, snapshot: *InputSnapshot) void {
        for (self.holds[0..self.hold_count]) |*entry| {
            setKeyAndAlias(snapshot, entry.slice(), entry.state == .down);
        }
        // The named actions are NOT derived here: the session applies its
        // `ActionMap` right after this, so injected input and a real keyboard
        // go through exactly the same map (`runtime/action_map.zig`).
        for (self.axes[0..self.axis_count]) |*axis| {
            snapshot.setAxis(axis.slice(), axis.value) catch {};
        }
        if (self.mouse) |position| {
            snapshot.setAxis(input_map.mouse_x_axis, position[0]) catch {};
            snapshot.setAxis(input_map.mouse_y_axis, position[1]) catch {};
        }
    }

    /// **The actions set by name**, over what the map made of the buttons: the
    /// session calls it right after the map.
    pub fn applyActions(self: *const InjectedInput, snapshot: *InputSnapshot) void {
        if (self.stated_count == 0) return;
        const map = self.actionMap();
        for (self.rows()) |*row| {
            const down = row.hold.state == .down;
            // The map has said what one let go is now, unless it has no such action.
            if (!down and map.find(row.hold.slice()) != null) continue;
            row.write(snapshot, down);
        }
    }

    /// **A frame of a recording that has the actions themselves**: every action
    /// of the map as the rows set it and at rest otherwise, whatever is bound to
    /// what now, then those the map no longer has.
    pub fn applyRecorded(self: *const InjectedInput, snapshot: *InputSnapshot) void {
        const map = self.actionMap();
        for (map.slice()) |*action| {
            const name = action.getName();
            if (name.len == 0) continue;
            const row = self.findStated(name);
            switch (action.kind) {
                .digital => snapshot.setAction(name, row != null and row.?.hold.state == .down) catch {},
                .axis => snapshot.setAxis(name, if (row) |found| found.value else 0) catch {},
            }
        }
        for (self.rows()) |*row| {
            if (map.find(row.hold.slice()) == null) row.write(snapshot, row.hold.state == .down);
        }
    }

    /// End the frame: count down timed presses and forget the keys whose
    /// release has now been written into the snapshot.
    pub fn endFrame(self: *InjectedInput) void {
        var index: usize = 0;
        while (index < self.hold_count) {
            if (self.holds[index].endFrame()) index += 1 else self.removeHold(index);
        }
        index = 0;
        while (index < self.stated_count) {
            const stated = self.rows();
            if (stated[index].hold.endFrame()) {
                index += 1;
                continue;
            }
            stated[index] = stated[stated.len - 1];
            self.stated_count -= 1;
        }
    }

    /// Release everything at once (Stop, a scene load, the end of a replay).
    /// `snapshot` gets the releases written straight away when one is given.
    pub fn clear(self: *InjectedInput, snapshot: ?*InputSnapshot) void {
        if (snapshot) |live| {
            for (self.holds[0..self.hold_count]) |*entry| setKeyAndAlias(live, entry.slice(), false);
            for (self.axes[0..self.axis_count]) |*axis| live.setAxis(axis.slice(), 0) catch {};
            for (self.rows()) |*row| row.write(live, false);
        }
        self.hold_count = 0;
        self.axis_count = 0;
        self.stated_count = 0;
        self.mouse = null;
    }

    /// Whether `name` is being held down right now (tests and the status line).
    pub fn isHeld(self: *const InjectedInput, name: []const u8) bool {
        for (self.holds[0..self.hold_count]) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.slice(), name) and entry.state == .down) return true;
        }
        const set = self.findStated(name) orelse return false;
        return set.hold.state == .down;
    }

    /// Keys and buttons held down right now.
    pub fn heldCount(self: *const InjectedInput) usize {
        var found: usize = 0;
        for (self.holds[0..self.hold_count]) |*entry| {
            if (entry.state == .down) found += 1;
        }
        return found;
    }

    /// Set an action by its own name until it is let go, or for the frames a
    /// press asks. An axis stays at its value until another is given, as a
    /// stick does; 0 lets it go.
    fn state(self: *InjectedInput, request: Request, axis: bool) Error!void {
        const name = request.name;
        if (name.len == 0 or name.len > max_name_len) return error.UnknownInput;
        const existing = self.findStated(name);
        if (request.phase == .release or (axis and request.value == 0)) {
            const row = existing orelse return;
            row.hold.state = .releasing;
            row.hold.remaining = null;
            row.value = 0;
            return;
        }
        const row = existing orelse new: {
            try self.makeRoom();
            self.stated_count += 1;
            break :new &self.rows()[self.stated_count - 1];
        };
        row.* = .{ .axis = axis, .value = if (axis) request.value else 1, .hold = .{
            .remaining = if (axis or request.phase == .hold) null else @max(request.frames, 1),
            .len = @intCast(name.len),
        } };
        @memcpy(row.hold.name[0..name.len], name);
    }

    fn findStated(self: *const InjectedInput, name: []const u8) ?*Stated {
        for (self.rows()) |*row| {
            if (std.ascii.eqlIgnoreCase(row.hold.slice(), name)) return row;
        }
        return null;
    }

    fn applyPhase(self: *InjectedInput, name: []const u8, request: Request) Error!void {
        switch (request.phase) {
            .release => self.beginRelease(name),
            .hold => try self.holdKey(name, null),
            .press => try self.holdKey(name, @max(request.frames, 1)),
        }
    }

    fn holdKey(self: *InjectedInput, name: []const u8, frames: ?u32) Error!void {
        if (name.len == 0 or name.len > max_name_len) return error.UnknownInput;
        if (self.find(name)) |existing| {
            existing.state = .down;
            existing.remaining = frames;
            return;
        }
        if (self.hold_count >= max_holds) return error.TooManyInputs;
        const slot = &self.holds[self.hold_count];
        slot.* = .{ .state = .down, .remaining = frames };
        @memcpy(slot.name[0..name.len], name);
        slot.len = @intCast(name.len);
        self.hold_count += 1;
    }

    /// Mark a held key for release: the next `apply` writes the key up (so the
    /// script sees `released()` once) and `endFrame` then forgets it.
    fn beginRelease(self: *InjectedInput, name: []const u8) void {
        const existing = self.find(name) orelse return;
        existing.state = .releasing;
        existing.remaining = null;
    }

    fn find(self: *InjectedInput, name: []const u8) ?*Hold {
        for (self.holds[0..self.hold_count]) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.slice(), name)) return entry;
        }
        return null;
    }

    fn removeHold(self: *InjectedInput, index: usize) void {
        self.holds[index] = self.holds[self.hold_count - 1];
        self.hold_count -= 1;
    }

    fn setAxis(self: *InjectedInput, name: []const u8, value: f32) Error!void {
        if (name.len > max_name_len) return error.UnknownInput;
        for (self.axes[0..self.axis_count]) |*axis| {
            if (std.ascii.eqlIgnoreCase(axis.slice(), name)) {
                axis.value = value;
                return;
            }
        }
        if (self.axis_count >= max_axes) return error.TooManyInputs;
        const slot = &self.axes[self.axis_count];
        slot.* = .{ .value = value };
        @memcpy(slot.name[0..name.len], name);
        slot.len = @intCast(name.len);
        self.axis_count += 1;
    }
};

/// Set a key and, for a name SDL spells with spaces, its space-free alias —
/// exactly what `input_map.KeyFeed` does for a real keyboard.
fn setKeyAndAlias(snapshot: *InputSnapshot, name: []const u8, down: bool) void {
    snapshot.setKey(name, down) catch {};
    if (std.mem.indexOfScalar(u8, name, ' ') == null) return;
    var buffer: [max_name_len]u8 = undefined;
    var len: usize = 0;
    for (name) |byte| {
        if (byte == ' ') continue;
        if (len == buffer.len) return;
        buffer[len] = byte;
        len += 1;
    }
    if (len != 0) snapshot.setKey(buffer[0..len], down) catch {};
}

/// The canonical `MouseN` name for what a caller wrote: `"Mouse1"`, `"1"`,
/// `"left"`, `"right"`, `"middle"`.
pub fn mouseButtonName(text: []const u8) ?[]const u8 {
    if (text.len == 0) return input_map.mouse_button_names[0];
    if (std.ascii.eqlIgnoreCase(text, "left")) return input_map.mouse_button_names[0];
    if (std.ascii.eqlIgnoreCase(text, "right")) return input_map.mouse_button_names[1];
    if (std.ascii.eqlIgnoreCase(text, "middle")) return input_map.mouse_button_names[2];
    for (input_map.mouse_button_names, 1..) |name, number| {
        if (std.ascii.eqlIgnoreCase(text, name)) return name;
        var digit: [1]u8 = .{'0' + @as(u8, @intCast(number))};
        if (std.mem.eql(u8, text, &digit)) return name;
    }
    return null;
}

test {
    _ = @import("input_tests.zig");
}
