//! **The input map** — named actions, and what presses them (docs/PROJECT_FORMAT.md
//! → "Input map").
//!
//! A game binds an ACTION, never a key: `jump`, `fire`, `Horizontal`. The map
//! from an action to the keys, mouse buttons, gamepad buttons and gamepad axes
//! that drive it lives in `project.json` under `"input"`, so rebinding is a
//! file edit (or the `set_input_map` op, or the `/input` sheet) and nothing in
//! the game changes.
//!
//! ```json
//! "input": {
//!   "Horizontal": { "kind": "axis", "keys": ["D", "Right"], "negative_keys": ["A", "Left"],
//!                   "axes": ["leftx"], "dead_zone": 0.15 },
//!   "jump":       { "keys": ["Space"], "buttons": ["south"] },
//!   "fire":       { "keys": ["Left Ctrl"], "mouse": ["left"], "axes": ["righttrigger"] }
//! }
//! ```
//!
//! **How it reaches the game.** Hosts report only RAW input — SDL key names,
//! `Mouse1`, gamepad button names, and the raw stick/trigger axes — into the
//! `scripting.InputSnapshot`. Once per stepped frame the session calls
//! `ActionMap.apply(snapshot)`, which writes each action's own name into the
//! same snapshot: a digital action into its ACTION table (which carries the
//! previous frame too, so `pressed`/`released` edges work with no extra
//! machinery) and an axis action as a named axis. Everything
//! downstream — `zigame.input.action("jump")`, a `Shooter`'s `fire`, the
//! `PlayerController` — is then one snapshot lookup by action name, and the
//! editor's preview, `zigame run`, a test and a replay all take the identical
//! path.
//!
//! The map holds its first 64 actions in place, so an ordinary game's map is a
//! plain value that allocates nothing; a map of more keeps them all on the heap
//! (`ActionMap.deinit`). A `Session` owns it and the injector borrows it. It is `core` tier on purpose (no SDL): `platform/`
//! turns a controller into raw axis names, this file turns raw names into a
//! game's vocabulary.
const std = @import("std");
const input = @import("../scripting/input.zig");
const action_shape = @import("action_shape.zig");
const action_context = @import("action_context.zig");
const action_extras = @import("action_extras.zig");
const gyro = @import("gyro.zig");
const trigger_feel = @import("trigger_feel.zig");
const pad_settings = @import("pad_settings.zig");

/// Longest action name (the snapshot's own limit, so an action name is always
/// reportable as a key).
pub const max_name_len: usize = input.max_name_len;
/// Longest binding name (`"Left Shift"`, `"righttrigger"`, a whole chord:
/// `"Left Ctrl+Left Shift+Backspace"`).
pub const max_binding_len: usize = 47;
/// Longest description.
pub const max_description_len: usize = 46;
/// The most inputs one chord holds together.
pub const max_chord: usize = 3;
/// Actions a map holds in place. A project declares as many as it likes
/// (docs/PROJECT_FORMAT.md -> "Input map"):
/// past these the map moves to the heap.
pub const inline_actions: usize = 64;
/// Bindings of one source kind on one action.
pub const max_bindings: usize = 6;

/// A digital action is down or up; an axis action carries `-1 … 1`.
pub const Kind = enum(u8) {
    digital = 0,
    axis = 1,
};

/// Where a binding's value comes from.
pub const Source = enum(u8) {
    /// An SDL key name (`"W"`, `"Space"`, `"Left Shift"`).
    key = 0,
    /// A mouse button, as the injector spells it (`"Mouse1"`).
    mouse = 1,
    /// A gamepad button (`"south"`, `"dpright"`, `"start"`).
    button = 2,
    /// A gamepad or pointer axis (`"leftx"`, `"righttrigger"`, `"mousedx"`).
    /// A leading `-` inverts it: `"-lefty"` is "stick up is positive".
    axis = 3,
};

/// One thing that drives an action.
pub const Binding = struct {
    source: Source = .key,
    /// +1 or -1: which end of an axis action this binding pushes. Axis sources
    /// carry the sign of their own `-` prefix here.
    sign: i8 = 1,
    name: [max_binding_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// **A chord** (`Left Ctrl+S`): where each `+` between two inputs is in
    /// `name`, the first `cut_count` of them.
    cuts: [max_chord - 1]u8 = @splat(0),
    cut_count: u8 = 0,

    /// `name` of `source`, a chord cut where its `+` are; null when it is
    /// empty or too long.
    pub fn init(source: Source, name: []const u8, sign: i8) ?Binding {
        if (name.len == 0 or name.len > max_binding_len) return null;
        var binding: Binding = .{ .source = source, .sign = sign };
        @memcpy(binding.name[0..name.len], name);
        binding.name_len = @intCast(name.len);
        binding.cut();
        return binding;
    }

    /// The binding as the file spells it, a chord whole.
    pub fn getName(self: *const Binding) []const u8 {
        return self.name[0..self.name_len];
    }

    /// Whether other inputs must be held for it to count.
    pub fn isChord(self: *const Binding) bool {
        return self.cut_count != 0;
    }

    /// The input that sets it off: a chord's last, else the whole name.
    pub fn main(self: *const Binding) []const u8 {
        if (self.cut_count == 0) return self.getName();
        return std.mem.trim(u8, self.name[self.cuts[self.cut_count - 1] + 1 .. self.name_len], " ");
    }

    /// A chord's `index`th input to hold (`cut_count` of them).
    pub fn held(self: *const Binding, index: usize) []const u8 {
        const from: usize = if (index == 0) 0 else self.cuts[index - 1] + 1;
        return std.mem.trim(u8, self.name[from..self.cuts[index]], " ");
    }

    /// Whether every input it needs held is held.
    pub fn heldDown(self: *const Binding, snapshot: *const input.InputSnapshot) bool {
        for (0..self.cut_count) |index| {
            const name = self.held(index);
            if (snapshot.isDown(name)) continue;
            // A trigger held is a button held.
            if (!isKnownAxis(name) or snapshot.axis(name) < chord_axis_down) return false;
        }
        return true;
    }

    /// `heldDown` for a device that only says which inputs are held
    /// (`HostInput.contains`).
    pub fn heldOn(self: *const Binding, device: anytype) bool {
        for (0..self.cut_count) |index| {
            if (!device.contains(self.held(index))) return false;
        }
        return true;
    }

    /// Where the `+` signs that join two inputs are. The keypad's own plus
    /// ("Keypad +") is a key, and so is a `+` alone.
    fn cut(self: *Binding) void {
        self.cut_count = 0;
        const name = self.getName();
        var from: usize = 0;
        for (name, 0..) |byte, index| {
            if (byte != '+' or self.cut_count == self.cuts.len) continue;
            const before = std.mem.trim(u8, name[from..index], " ");
            const after = std.mem.trim(u8, name[index + 1 ..], " ");
            if (before.len == 0 or after.len == 0 or std.ascii.eqlIgnoreCase(before, "Keypad")) continue;
            self.cuts[self.cut_count] = @intCast(index);
            self.cut_count += 1;
            from = index + 1;
        }
    }
};

/// How far a trigger is pulled before it counts as held in a chord.
const chord_axis_down: f32 = 0.5;

/// **When an action's buttons count** (docs/PROJECT_FORMAT.md -> "Tap, hold and
/// the others"). All but `press` remember what was pressed
/// (`runtime/action_memory.zig`).
pub const Trigger = enum(u8) {
    /// Down while a button is.
    press = 0,
    /// One frame, as a button that was down no longer than `seconds` is let go.
    tap = 1,
    /// Down once a button has been down longer than `seconds`.
    hold = 2,
    /// Down from the second of two presses within `seconds`, while it is held.
    double_tap = 3,
    /// One frame at the press, again after `delay`, then every `seconds`.
    repeat = 4,
    /// Each press turns it on, or off again.
    toggle = 5,
    /// Down once the actions of `combo` were pressed one after another, no
    /// more than `seconds` between two.
    combo = 6,

    /// The time a trigger takes when the file gives none.
    pub fn defaultSeconds(self: Trigger) f32 {
        return switch (self) {
            .press, .toggle => 0,
            .tap => 0.2,
            .hold => 0.4,
            .double_tap => 0.3,
            .repeat => 0.1,
            .combo => 0.4,
        };
    }
};

/// How long `repeat` waits before its second press when the file does not say.
pub const default_delay: f32 = 0.4;
/// The longest a trigger's time may be.
pub const max_seconds: f32 = 10;
/// The most actions one combo has, and the longest text of them.
pub const max_combo: usize = 8;
pub const max_combo_len: usize = 127;

/// One named action and everything bound to it.
pub const Action = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    kind: Kind = .digital,
    /// Below this, an analogue source reads as nothing (a resting stick is
    /// never exactly zero). The remaining range is rescaled to `0 … 1`, so the
    /// dead zone costs no travel.
    dead_zone: f32 = 0.15,
    /// Negate the result (a player's "invert look").
    invert: bool = false,
    /// Multiply the result. 1 is the source as it comes.
    scale: f32 = 1,
    /// What this action is for, in the drawer and `zigame input ls`.
    description: [max_description_len + 1]u8 = @splat(0),
    description_len: u8 = 0,
    bindings: [max_bindings * 2]Binding = @splat(.{}),
    binding_count: u8 = 0,
    /// When a button counts, and its time (0: the trigger's own).
    trigger: Trigger = .press,
    seconds: f32 = 0,
    /// `repeat`'s wait before its second press (0: `default_delay`).
    delay: f32 = 0,
    /// `combo`'s actions in order, commas between them.
    combo: Text(max_combo_len) = .{},
    /// The contexts it belongs to (`ActionMap.contexts`), a bit each; none is
    /// always on.
    contexts: action_context.Set = 0,
    /// How a stick and the mouse count, past the dead zone, `invert` and
    /// `scale` above.
    reach: f32 = 1,
    curve: f32 = 1,
    round: bool = false,
    mouse_scale: f32 = 1,
    mouse_curve: f32 = 1,
    /// What the player's own controls page calls it: text or an `@key` of
    /// `strings.json`; empty is its name in words (`runtime/control_rows.zig`).
    label: Text(max_name_len) = .{},
    /// Whether a player of this game has it at all: that page, the touch
    /// screen's buttons and the options leave out the others. `input.controls`
    /// says it for every action at once.
    player: bool = true,
    /// Whether it is kept down while it lasts (sprint, aim), so a player may
    /// press it once instead; null: its name says (`player_settings.isHeld`).
    held: ?bool = null,
    /// How the trigger behind it pushes back, on a controller that can
    /// (docs/PROJECT_FORMAT.md -> "Triggers").
    feel: trigger_feel.Feel = .{},
    /// How fast the stick is, beside the mouse's own, and turning the
    /// controller: a player's settings, never the project's.
    stick_scale: f32 = 1,
    gyro_scale: f32 = 1,
    /// **Press once instead of holding** (a player's own setting, never the
    /// project's): each press turns the action on, or off again.
    toggled: bool = false,
    /// What the file said about it that cannot be (`zigame check` says each).
    trouble: action_extras.Trouble = .{},

    pub fn getName(self: *const Action) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn getDescription(self: *const Action) []const u8 {
        return self.description[0..self.description_len];
    }

    /// The bindings actually in use.
    pub fn slice(self: *const Action) []const Binding {
        return self.bindings[0..self.binding_count];
    }

    /// Add one binding. A name that is empty, too long, or one binding past the
    /// limit is dropped (and said so by the caller, which knows the file).
    pub fn bind(self: *Action, source: Source, name: []const u8, sign: i8) bool {
        if (self.binding_count >= self.bindings.len) return false;
        self.bindings[self.binding_count] = Binding.init(source, name, sign) orelse return false;
        self.binding_count += 1;
        return true;
    }

    /// Forget every binding of one source kind (what a rebind replaces).
    pub fn clearSource(self: *Action, source: Source, sign: i8) void {
        var index: usize = 0;
        while (index < self.binding_count) {
            const entry = &self.bindings[index];
            if (entry.source == source and entry.sign == sign) {
                self.bindings[index] = self.bindings[self.binding_count - 1];
                self.binding_count -= 1;
                continue;
            }
            index += 1;
        }
    }

    fn setName(self: *Action, name: []const u8) void {
        const length = @min(name.len, max_name_len);
        @memcpy(self.name[0..length], name[0..length]);
        self.name[length] = 0;
        self.name_len = @intCast(length);
    }

    pub fn setDescription(self: *Action, text: []const u8) void {
        const length = @min(text.len, self.description.len - 1);
        @memcpy(self.description[0..length], text[0..length]);
        self.description[length] = 0;
        self.description_len = @intCast(length);
    }

    /// This action's value from the raw input in `snapshot`: 0 or 1 for a
    /// digital action, `-1 … 1` for an axis one.
    ///
    /// Edges (`pressed`/`released`) are NOT computed here: `ActionMap.apply`
    /// writes the action into the snapshot under its own name, and the
    /// snapshot's own previous-frame state answers those — one mechanism for a
    /// key and for an action.
    pub fn value(self: *const Action, snapshot: *const input.InputSnapshot) f32 {
        return self.valueBut(snapshot, 0);
    }

    /// What the map wrote into `snapshot` for it this frame, as `value` gives
    /// it, whether or not a menu took it since.
    pub fn written(self: *const Action, snapshot: *const input.InputSnapshot) f32 {
        return switch (self.kind) {
            .digital => if (snapshot.actionHeld(self.getName())) 1 else 0,
            .axis => snapshot.ownAxis(self.getName()),
        };
    }

    /// `value`, leaving out the bindings `skip` has a bit for (one a context
    /// above took, or one that must be let go first).
    pub fn valueBut(self: *const Action, snapshot: *const input.InputSnapshot, skip: u16) f32 {
        // The two ends of a digital axis are counted apart and summed, so
        // holding A and D at once is 0 rather than whichever was declared
        // first — which is what a person expects and what every host did
        // before the map existed.
        var positive: f32 = 0;
        var negative: f32 = 0;
        var analogue: f32 = 0;
        var turned: f32 = 0;
        for (self.slice(), 0..) |*binding, index| {
            if (skip & bindingBit(index) != 0) continue;
            if (binding.isChord() and !binding.heldDown(snapshot)) continue;
            const sign: f32 = @floatFromInt(binding.sign);
            const name = binding.main();
            switch (binding.source) {
                .key, .mouse, .button => {
                    if (!snapshot.isDown(name)) continue;
                    if (sign < 0) negative = -1 else positive = 1;
                },
                .axis => {
                    const raw = snapshot.axis(name) * sign;
                    // Most of them, most of the time: no shape makes anything of an axis at rest.
                    if (raw == 0) continue;
                    // ⚠ A DIGITAL action takes an axis in its own direction
                    // only: `-lefty` is the stick pushed up, and the stick
                    // pushed down is not a weaker version of it. Reading the
                    // magnitude made one push press `ui_up` AND `ui_down`, so
                    // a menu walked up and straight back down every frame
                    // (live drive, 2026-09-24).
                    if (self.kind == .digital and raw < 0) continue;
                    // Mouse deltas (`mousedx`/`mousedy`) are relative pixel motions,
                    // not drifting analog sticks: no dead zone, so 1px aim works.
                    const form = self.shape();
                    const shaped = action_shape.shaped(&form, snapshot, name, raw);
                    // Hands that turn the controller aim on top of the stick.
                    if (action_shape.isMotion(name)) {
                        turned += shaped;
                    } else if (@abs(shaped) > @abs(analogue)) analogue = shaped;
                },
            }
        }
        // A key wins over a stick only when it is actually held: a full-throw
        // key press and a half-over stick must both be able to be the answer.
        const digital = positive + negative;
        var result = if (@abs(digital) >= @abs(analogue)) digital else analogue;
        if (turned != 0) result += turned;
        result *= self.scale;
        if (self.invert) result = -result;
        if (self.kind == .digital) return if (@abs(result) > @max(self.dead_zone, 1e-4)) 1 else 0;
        return std.math.clamp(result, -1, 1);
    }

    fn shape(self: *const Action) action_shape.Shape {
        return .{ .dead_zone = self.dead_zone, .reach = self.reach, .curve = self.curve, .round = self.round, .mouse_scale = self.mouse_scale, .mouse_curve = self.mouse_curve, .stick_scale = self.stick_scale, .gyro_scale = self.gyro_scale };
    }

    /// Its bindings to how the controller turns.
    fn motionBits(self: *const Action) u16 {
        var bits: u16 = 0;
        for (self.slice(), 0..) |*binding, index| {
            if (binding.source == .axis and action_shape.isMotion(binding.main())) bits |= bindingBit(index);
        }
        return bits;
    }

    /// The trigger's time, its own default when the file gave none.
    pub fn time(self: *const Action) f32 {
        return if (self.seconds > 0) self.seconds else self.trigger.defaultSeconds();
    }

    /// Whether what it is now depends on what was pressed before.
    pub fn remembers(self: *const Action) bool {
        if (self.kind == .digital and (self.trigger != .press or self.toggled)) return true;
        for (self.slice()) |*binding| {
            if (binding.isChord()) return true;
        }
        return false;
    }
};

/// A binding's place in a set of an action's bindings.
pub fn bindingBit(index: usize) u16 {
    return @as(u16, 1) << @intCast(index);
}

/// See `action_shape.applyDeadZone`.
pub const applyDeadZone = action_shape.applyDeadZone;
/// See `action_shape.isMouseMotion`.
pub const isMouseMotion = action_shape.isMouseMotion;

/// Every action a project understands, as many as it declares. Up to
/// `inline_actions` it is a plain value (copy it freely); past them every
/// action lives in `heap`, which the map owns: one owner calls `deinit`, and
/// a copy only borrows. A session keeps one and hands the injector a pointer.
pub const ActionMap = struct {
    actions: [inline_actions]Action = @splat(.{}),
    /// Every action once there are more than `inline_actions` (its length is
    /// the room; `count` of it are used), on `allocator`.
    heap: []Action = &.{},
    allocator: ?std.mem.Allocator = null,
    count: usize = 0,
    /// **The project's rumble switch** (`"input": { "haptics": false }`,
    /// docs/PROJECT_FORMAT.md -> "Rumble"). Off turns every rumble into a
    /// recorded no-op; the requests still reach the event trace.
    haptics: bool = true,
    /// `input.haptics` was there and was not `true`/`false`. The switch then
    /// stays on, and `zigame check` names it.
    haptics_invalid: bool = false,
    /// **How many people play at this machine** (`"input": { "local_players":
    /// 2 }`, docs/PROJECT_FORMAT.md -> "Gamepads"): with more than one, each
    /// controller drives its own player.
    local_players: u8 = 1,
    /// `input.local_players` was there and was not 1 … `max_local_players`. It
    /// then counts as 1, and `zigame check` names it.
    local_players_invalid: bool = false,
    /// **The join screen** (`"input": { "join_screen": false }` turns it
    /// off; docs/PROJECT_FORMAT.md -> "The join screen"): with two or more
    /// local players each person presses a button to take a seat before play.
    /// Off, the controllers are dealt as they were before it.
    join_screen: bool = true,
    /// `input.join_screen` was there and was not `true`/`false`.
    join_screen_invalid: bool = false,
    /// How many seats must be taken before Start ends the join screen
    /// (`input.join_minimum`); 1 lets one person play against the computer.
    join_minimum: u8 = 1,
    /// `input.join_minimum` was there and was not 1 … `max_local_players`.
    join_minimum_invalid: bool = false,
    /// **One keyboard, several people** (`"input": { "keyboard_hands": ["p1_",
    /// "p2_"] }`, docs/PROJECT_FORMAT.md): on the join
    /// screen each hand is a device of its own, its keys the ones its prefixed
    /// actions bind. `hand_count` of them are used.
    hands: [max_hands]Hand = @splat(.{}),
    hand_count: usize = 0,
    /// `input.keyboard_hands` held something that cannot be a hand (said by
    /// `zigame check`); the rest are kept.
    hands_invalid: bool = false,
    /// **What takes a seat on the join screen** (`input.join_actions`): none
    /// named is `default_join_actions`.
    join_actions: [max_join_actions]Text(max_name_len) = @splat(.{}),
    join_action_count: usize = 0,
    /// `input.join_actions` was there and was not a list of 1 to
    /// `max_join_actions` names; the defaults stand.
    join_actions_invalid: bool = false,
    /// **What the player may be doing** (`input.contexts`, docs/PROJECT_FORMAT.md
    /// -> "Contexts"): the actions of one count only while it is on.
    contexts: action_context.Contexts = .{},
    /// **What a player of this game has** (`input.controls`): the list's own
    /// state, the names being `player` on each action.
    controls: Controls = .{},
    /// What the project says of its controllers: rumble patterns, what a lost
    /// one does, whether one joins during play.
    pads: pad_settings.PadSettings = .{},
    /// **Slower timing** (a player's own setting, never the project's): every
    /// trigger's time, this many times as long.
    timing: f32 = 1,
    /// When turning the controller counts (a player's own setting too).
    turning: Turning = .always,

    pub const Turning = union(enum) {
        always,
        /// While the left trigger is held, in a game with no action to aim.
        left_trigger,
        /// While the action at this place in the map is down.
        action: usize,
    };

    /// Free the heap a map of more than `inline_actions` holds. The owner's
    /// call; a copy must not make it.
    pub fn deinit(self: *ActionMap) void {
        if (self.allocator) |allocator| allocator.free(self.heap);
        self.* = undefined;
    }

    /// A map of its own with the same actions; the caller calls `deinit`.
    pub fn clone(self: *const ActionMap, allocator: std.mem.Allocator) error{OutOfMemory}!ActionMap {
        var copy = self.*;
        if (self.heap.len > 0) {
            copy.heap = try allocator.dupe(Action, self.heap);
            copy.allocator = allocator;
        }
        return copy;
    }

    /// The actions in declaration order.
    pub fn slice(self: *const ActionMap) []const Action {
        return @constCast(self).sliceMut();
    }

    /// The `index`th action, to change.
    pub fn at(self: *ActionMap, index: usize) *Action {
        return &self.sliceMut()[index];
    }

    fn sliceMut(self: *ActionMap) []Action {
        return if (self.heap.len > 0) self.heap[0..self.count] else self.actions[0..self.count];
    }

    /// The action called `name` (case-insensitive), or null.
    pub fn find(self: *const ActionMap, name: []const u8) ?*const Action {
        return @constCast(self).findMut(name);
    }

    fn findMut(self: *ActionMap, name: []const u8) ?*Action {
        for (self.sliceMut()) |*action| {
            if (std.ascii.eqlIgnoreCase(action.getName(), name)) return action;
        }
        return null;
    }

    /// The action called `name`, adding an empty one when there is none (null
    /// for an empty name). Past `inline_actions` the map moves to the heap,
    /// on `allocator` (and stays on the allocator it first took).
    pub fn ensure(self: *ActionMap, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?*Action {
        return self.ensureOn(allocator, name);
    }

    /// `ensure` with no allocator: a map that may not grow past its own room
    /// (the comptime defaults) gets `OutOfMemory` there.
    fn ensureOn(self: *ActionMap, allocator: ?std.mem.Allocator, name: []const u8) error{OutOfMemory}!?*Action {
        if (self.findMut(name)) |found| return found;
        if (name.len == 0) return null;
        try self.makeRoom(allocator);
        self.count += 1;
        const slot = &self.sliceMut()[self.count - 1];
        slot.* = .{};
        slot.setName(name);
        return slot;
    }

    /// Room for one more action: the inline table, else the heap (moved
    /// there whole at the first action past it, then doubled when full).
    fn makeRoom(self: *ActionMap, allocator: ?std.mem.Allocator) error{OutOfMemory}!void {
        if (self.heap.len == 0) {
            if (self.count < inline_actions) return;
            const gpa = self.allocator orelse allocator orelse return error.OutOfMemory;
            const heap = try gpa.alloc(Action, inline_actions * 2);
            @memcpy(heap[0..self.count], self.actions[0..self.count]);
            self.heap = heap;
            self.allocator = gpa;
            return;
        }
        if (self.count < self.heap.len) return;
        self.heap = try self.allocator.?.realloc(self.heap, self.heap.len * 2);
    }

    /// Forget the action called `name`. True when there was one.
    pub fn remove(self: *ActionMap, name: []const u8) bool {
        const actions = self.sliceMut();
        for (actions, 0..) |*action, index| {
            if (!std.ascii.eqlIgnoreCase(action.getName(), name)) continue;
            // Order is the file's order and the drawer's; keep it.
            std.mem.copyForwards(Action, actions[index .. actions.len - 1], actions[index + 1 ..]);
            self.count -= 1;
            return true;
        }
        return false;
    }

    /// Whether an action's value depends on more than what is held right now: a
    /// tap, a chord, a context. Such a map is applied through a player's
    /// `action_memory.Memory`; every other one with `apply` alone.
    pub fn remembers(self: *const ActionMap) bool {
        if (self.contexts.count != 0) return true;
        for (self.slice()) |*action| {
            if (action.remembers()) return true;
        }
        return false;
    }

    /// Whether any action says how its trigger feels.
    pub fn hasFeels(self: *const ActionMap) bool {
        for (self.slice()) |*action| if (action.feel.kind != .none) return true;
        return false;
    }

    /// Whether any action follows how the controller turns.
    pub fn hasMotion(self: *const ActionMap) bool {
        for (self.slice()) |*action| if (action.motionBits() != 0) return true;
        return false;
    }

    /// Whether how the controller turns counts for nothing now: its player is
    /// not aiming.
    pub fn restsMotion(self: *const ActionMap, snapshot: *const input.InputSnapshot) bool {
        return switch (self.turning) {
            .always => false,
            .left_trigger => snapshot.axis("lefttrigger") < chord_axis_down,
            .action => |index| index >= self.count or !snapshot.actionDown(self.slice()[index].getName()),
        };
    }

    /// The bindings of `action` that `restsMotion` leaves out.
    pub fn restingBits(self: *const ActionMap, action: *const Action, snapshot: *const input.InputSnapshot) u16 {
        if (self.turning == .always) return 0;
        const bits = action.motionBits();
        return if (bits != 0 and self.restsMotion(snapshot)) bits else 0;
    }

    /// **Write every action's own value into `snapshot`.** The session calls it
    /// once per stepped frame, after the host's raw input and after any
    /// injection, so everything downstream reads actions by name.
    pub fn apply(self: *const ActionMap, snapshot: *input.InputSnapshot) void {
        var place: usize = 0;
        for (self.slice()) |*action| {
            const name = action.getName();
            if (name.len == 0) continue;
            switch (action.kind) {
                .digital => snapshot.setNextAction(&place, name, action.value(snapshot) != 0) catch {},
                .axis => snapshot.setAxis(name, action.valueBut(snapshot, self.restingBits(action, snapshot))) catch {},
            }
        }
    }

    /// Whether a named action is down right now. False for an action nobody
    /// declared, so a component bound to a typo does nothing rather than
    /// something surprising.
    pub fn down(self: *const ActionMap, snapshot: *const input.InputSnapshot, name: []const u8) bool {
        const action = self.find(name) orelse return false;
        return switch (action.kind) {
            .digital => action.value(snapshot) != 0,
            .axis => @abs(action.value(snapshot)) > 0,
        };
    }

    /// The value of a named action (0/1 or `-1 … 1`), 0 when there is none.
    pub fn value(self: *const ActionMap, snapshot: *const input.InputSnapshot, name: []const u8) f32 {
        const action = self.find(name) orelse return 0;
        return action.value(snapshot);
    }

    // ─── Keyboard hands and the join actions (docs/PROJECT_FORMAT.md) ──

    /// Hand `index`'s prefix (`p1_`).
    pub fn handPrefix(self: *const ActionMap, index: usize) []const u8 {
        return self.hands[index].prefix.slice();
    }

    /// What the join screen calls hand `index`: the file's `name`, else the
    /// left and the right hand of two, else "Hand 3".
    pub fn handName(self: *const ActionMap, index: usize) []const u8 {
        const own = self.hands[index].name.slice();
        if (own.len != 0) return own;
        if (self.hand_count == 2) return if (index == 0) "Left hand" else "Right hand";
        const numbered = [_][]const u8{ "Hand 1", "Hand 2", "Hand 3", "Hand 4" };
        return numbered[@min(index, numbered.len - 1)];
    }

    /// The hand whose prefix `action` begins with (the longest, if two do).
    pub fn handOf(self: *const ActionMap, action: []const u8) ?usize {
        var found: ?usize = null;
        for (self.hands[0..self.hand_count], 0..) |*hand, index| {
            const prefix = hand.prefix.slice();
            if (action.len <= prefix.len or !std.ascii.startsWithIgnoreCase(action, prefix)) continue;
            if (found == null or prefix.len > self.hands[found.?].prefix.len) found = index;
        }
        return found;
    }

    /// **Whose key `key` is**: the first hand with a prefixed action that
    /// binds it, or null for a key no hand owns (Esc, Enter).
    pub fn keyOwner(self: *const ActionMap, key: []const u8) ?usize {
        if (self.hand_count == 0) return null;
        for (0..self.hand_count) |hand| {
            for (self.slice()) |*action| {
                if (self.handOf(action.getName()) != hand) continue;
                for (action.slice()) |*binding| {
                    if (binding.source == .key and std.ascii.eqlIgnoreCase(binding.main(), key)) return hand;
                }
            }
        }
        return null;
    }

    /// How many actions take a seat on the join screen.
    pub fn joinActionCount(self: *const ActionMap) usize {
        return if (self.join_action_count == 0) default_join_actions.len else self.join_action_count;
    }

    /// The `index`th of them.
    pub fn joinAction(self: *const ActionMap, index: usize) []const u8 {
        return if (self.join_action_count == 0) default_join_actions[index] else self.join_actions[index].slice();
    }

    /// **Hand `hand`'s key that takes a seat**, as the screen says it and a
    /// play test presses it: its prefixed join action's first key
    /// (`p1_light`: F), else a join action's key the hand owns.
    pub fn handJoinKey(self: *const ActionMap, hand: usize) ?[]const u8 {
        var buffer: [max_name_len * 2]u8 = undefined;
        for (0..self.joinActionCount()) |index| {
            const name = std.fmt.bufPrint(&buffer, "{s}{s}", .{ self.handPrefix(hand), self.joinAction(index) }) catch continue;
            const own = self.find(name) orelse continue;
            if (firstKey(own)) |key| return key;
        }
        for (0..self.joinActionCount()) |index| {
            const action = self.find(self.joinAction(index)) orelse continue;
            for (action.slice()) |*binding| {
                if (binding.source == .key and binding.sign > 0 and !binding.isChord() and self.keyOwner(binding.getName()) == hand) return binding.getName();
            }
        }
        return null;
    }

    fn firstKey(action: *const Action) ?[]const u8 {
        for (action.slice()) |*binding| {
            if (binding.source == .key and binding.sign > 0 and !binding.isChord()) return binding.getName();
        }
        return null;
    }

    /// **A hand's actions by their plain names, in the seat it holds**: with
    /// hand `hand` in this player's seat, `p2_light` down is `light` down too,
    /// so the seat's fighter or script reads the same names whichever hand
    /// sat there. Call it after `apply` on every player's snapshot (null: no
    /// hand holds the seat), so what a hand lent is let go when it leaves;
    /// `capturing` (a menu has the input) takes the lent names as
    /// `latchGameActions` takes the game's own.
    pub fn applyHand(self: *const ActionMap, snapshot: *input.InputSnapshot, hand: ?usize, capturing: bool) void {
        self.lend(snapshot, hand, capturing, false);
    }

    /// `applyHand` for a recording that has the actions themselves: a digital
    /// one is in it as it came out, an axis as its own buttons gave it.
    pub fn applyHandAxes(self: *const ActionMap, snapshot: *input.InputSnapshot, hand: ?usize, capturing: bool) void {
        self.lend(snapshot, hand, capturing, true);
    }

    fn lend(self: *const ActionMap, snapshot: *input.InputSnapshot, hand: ?usize, capturing: bool, axes_alone: bool) void {
        if (self.hand_count == 0) return;
        var buffer: [max_name_len * 2]u8 = undefined;
        for (self.slice()) |*action| {
            const name = action.getName();
            const owner = self.handOf(name) orelse continue;
            const plain = name[self.handPrefix(owner).len..];
            const own = self.find(plain);
            // The holding hand's own action for this plain name, if it has one.
            const lent: ?*const Action = if (hand) |holder| blk: {
                const full = std.fmt.bufPrint(&buffer, "{s}{s}", .{ self.handPrefix(holder), plain }) catch break :blk null;
                break :blk self.find(full);
            } else null;
            const mine = if (own) |found| found.written(snapshot) else 0;
            const borrowed = if (lent) |found| found.written(snapshot) else 0;
            switch (if (own) |found| found.kind else action.kind) {
                .digital => if (!axes_alone) {
                    snapshot.setAction(plain, mine != 0 or borrowed != 0) catch {};
                    if (capturing and own == null) snapshot.latchAction(plain);
                },
                .axis => if (own == null)
                    snapshot.setAxis(plain, if (capturing) 0 else borrowed) catch {}
                else
                    snapshot.coverAxis(plain, if (mine != 0) mine else borrowed),
            }
        }
    }

    /// The raw inputs a digital action is bound to, for the injector: pressing
    /// an ACTION presses the keys and buttons behind it (a chord's every one),
    /// which is what makes a recorded session survive a rebinding
    /// (docs/TESTING.md).
    pub fn pressNames(self: *const ActionMap, name: []const u8, out: [][]const u8) []const []const u8 {
        const action = self.find(name) orelse return out[0..0];
        var found: usize = 0;
        for (action.slice()) |*binding| {
            if (binding.source == .axis) continue;
            if (binding.sign < 0) continue;
            if (found + binding.cut_count >= out.len) break;
            for (0..binding.cut_count) |index| out[found + index] = binding.held(index);
            out[found + binding.cut_count] = binding.main();
            found += binding.cut_count + 1;
        }
        return out[0..found];
    }

    /// Whether pressing what is behind `name` is not yet the action: a hold, a
    /// double tap, a combo. The injector sets such an action itself.
    pub fn takesTime(self: *const ActionMap, name: []const u8) bool {
        const action = self.find(name) orelse return false;
        return action.kind == .digital and action.trigger != .press;
    }

    /// **The rows a player's snapshot borrows for this map** past its own
    /// tables (`InputSnapshot.lend`): none for an ordinary game, so its cost
    /// is what it always was. Past them, every digital action, every axis
    /// action beside the host's own axes, and every key, mouse and pad button
    /// a binding names get a row, with the snapshot's own tables to spare
    /// for actions a rebinding left behind and keys nothing binds.
    pub fn snapshotRows(self: *const ActionMap, allocator: std.mem.Allocator) error{OutOfMemory}!SnapshotRows {
        var rows: SnapshotRows = .{};
        var digital: usize = 0;
        var axes: usize = 0;
        var named: usize = 0;
        for (self.slice()) |*action| {
            switch (action.kind) {
                .digital => digital += 1,
                .axis => axes += 1,
            }
            for (action.slice()) |*binding| named += rawNames(binding);
        }
        if (digital > input.inline_actions) rows.actions = digital;
        if (axes + host_axes > input.max_axes) rows.axes = axes + host_axes;
        const pages = @max(1, (digital + 63) / 64, (axes + 7) / 8);
        if (pages > 1) rows.frame_pages = pages;
        if (named <= key_room) return rows;
        // Distinct names, sorted rather than compared pairwise: a stranger's
        // file may bind many thousands.
        const names = try allocator.alloc([]const u8, named);
        defer allocator.free(names);
        var filled: usize = 0;
        for (self.slice()) |*action| {
            for (action.slice()) |*binding| {
                for (0..binding.cut_count) |index| {
                    names[filled] = binding.held(index);
                    filled += 1;
                }
                if (binding.source == .axis) continue;
                names[filled] = binding.main();
                filled += 1;
            }
        }
        std.mem.sort([]const u8, names, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.less);
        var distinct: usize = 0;
        var spaced: usize = 0;
        for (names, 0..) |name, index| {
            if (index != 0 and std.ascii.eqlIgnoreCase(name, names[index - 1])) continue;
            distinct += 1;
            spaced += @intFromBool(std.mem.indexOfScalar(u8, name, ' ') != null);
        }
        // A press injected by name also sets the name without its spaces
        // (`harness/input.zig`: "Key 9" is "Key9" too), so those come twice.
        if (distinct > key_room) rows.keys = distinct + spaced;
        return rows;
    }
};

/// The keys and buttons one binding names: a chord has several, an axis none
/// of its own.
fn rawNames(binding: *const Binding) usize {
    return binding.cut_count + @as(usize, @intFromBool(binding.source != .axis));
}

/// What `ActionMap.snapshotRows` asks for, per player.
pub const SnapshotRows = struct {
    keys: usize = 0,
    axes: usize = 0,
    actions: usize = 0,
    /// Pages of a network input frame past the first (`net/input_frame.zig`):
    /// the session keeps each slot's frame in that many.
    frame_pages: usize = 0,

    pub fn any(self: SnapshotRows) bool {
        return self.keys + self.axes + self.actions > 0;
    }
};

/// Axes a host reports on its own (two sticks, two triggers, how the
/// controller turns, the mouse's motion, position and wheel), which share a
/// snapshot's axis table with the axis actions.
const host_axes: usize = 14;
/// Distinct bound names past which the map lends key rows, one for each and
/// one more for each spaceless spelling: a snapshot's own table keeps the
/// other 16 of its rows, and then all of them, for keys nothing binds.
const key_room: usize = input.max_keys - 16;

// ─── The defaults ──────────────────────────────────────────────────────────

/// The eight digital actions and two axes every project gets when it declares
/// no `input` of its own — the vocabulary `inject_input`, the templates, the
/// behaviour components and `docs/SCRIPTING.md` are written against.
///
/// Keyboard **and** gamepad from the start: a project that never touches
/// `project.json` still plays with a controller, which is the whole point of
/// having the map be the default rather than the exception.
pub const defaults = struct {
    const D = struct {
        name: []const u8,
        kind: Kind = .digital,
        keys: []const []const u8 = &.{},
        negative_keys: []const []const u8 = &.{},
        mouse: []const []const u8 = &.{},
        buttons: []const []const u8 = &.{},
        negative_buttons: []const []const u8 = &.{},
        axes: []const []const u8 = &.{},
        dead_zone: f32 = 0.15,
        description: []const u8 = "",
    };

    pub const table = [_]D{
        .{ .name = "Horizontal", .kind = .axis, .keys = &.{ "D", "Right" }, .negative_keys = &.{ "A", "Left" }, .buttons = &.{"dpright"}, .negative_buttons = &.{"dpleft"}, .axes = &.{"leftx"}, .description = "Left and right" },
        .{ .name = "Vertical", .kind = .axis, .keys = &.{ "W", "Up" }, .negative_keys = &.{ "S", "Down" }, .buttons = &.{"dpup"}, .negative_buttons = &.{"dpdown"}, .axes = &.{"-lefty"}, .description = "Forward and back" },
        .{ .name = "LookX", .kind = .axis, .axes = &.{ "rightx", "mousedx" }, .dead_zone = 0.2, .description = "Turn: right stick or the mouse" },
        .{ .name = "LookY", .kind = .axis, .axes = &.{ "-righty", "-mousedy" }, .dead_zone = 0.2, .description = "Look up and down" },
        .{ .name = "left", .keys = &.{ "A", "Left" }, .buttons = &.{"dpleft"}, .description = "Move left" },
        .{ .name = "right", .keys = &.{ "D", "Right" }, .buttons = &.{"dpright"}, .description = "Move right" },
        .{ .name = "up", .keys = &.{ "W", "Up" }, .buttons = &.{"dpup"}, .description = "Move up or forward" },
        .{ .name = "down", .keys = &.{ "S", "Down" }, .buttons = &.{"dpdown"}, .description = "Move down or back" },
        .{ .name = "jump", .keys = &.{"Space"}, .buttons = &.{"south"}, .description = "Jump" },
        .{ .name = "fire", .keys = &.{"Left Ctrl"}, .mouse = &.{"Mouse1"}, .buttons = &.{"west"}, .axes = &.{"righttrigger"}, .dead_zone = 0.3, .description = "Attack or shoot" },
        .{ .name = "interact", .keys = &.{"E"}, .buttons = &.{"north"}, .description = "Use the thing in front of you" },
        .{ .name = "pause", .keys = &.{"Escape"}, .buttons = &.{"start"}, .description = "Pause" },
        // The six a SCREEN reads (docs/UI.md -> "Navigation"). They are their
        // own actions rather than a reuse of `up`/`down`/`jump` because a menu
        // must still work while the game's own actions are muted, and because
        // a person rebinding "move up" must not silently rebind "menu up".
        .{ .name = "ui_up", .keys = &.{ "Up", "W" }, .buttons = &.{"dpup"}, .axes = &.{"-lefty"}, .dead_zone = 0.5, .description = "Menu: move the focus up" },
        .{ .name = "ui_down", .keys = &.{ "Down", "S" }, .buttons = &.{"dpdown"}, .axes = &.{"lefty"}, .dead_zone = 0.5, .description = "Menu: move the focus down" },
        .{ .name = "ui_left", .keys = &.{ "Left", "A" }, .buttons = &.{"dpleft"}, .axes = &.{"-leftx"}, .dead_zone = 0.5, .description = "Menu: move the focus left" },
        .{ .name = "ui_right", .keys = &.{ "Right", "D" }, .buttons = &.{"dpright"}, .axes = &.{"leftx"}, .dead_zone = 0.5, .description = "Menu: move the focus right" },
        // ⚠ No mouse binding: a click presses what is UNDER the pointer, which
        // is a hit test and not an action (`ui/stack.zig`). Binding Mouse1 here
        // would press the focused button wherever the click landed.
        .{ .name = "ui_accept", .keys = &.{ "Return", "Space" }, .buttons = &.{"south"}, .description = "Menu: press the focused button" },
        .{ .name = "ui_back", .keys = &.{ "Escape", "Backspace" }, .buttons = &.{"east"}, .description = "Menu: go back" },
        // The join screen's two (`runtime/join.zig`): any press takes a
        // seat, and these then play and give the seat back. Read per device:
        // a controller's buttons and sticks, the keyboard's keys, clicks and
        // (in the browser) touch controls. A click anywhere plays, so Mouse1
        // is bound here, unlike `ui_accept`.
        .{ .name = "ui_join_start", .keys = &.{ "Return", "Keypad Enter" }, .mouse = &.{"Mouse1"}, .buttons = &.{"start"}, .description = "Join screen: play" },
        .{ .name = "ui_join_leave", .keys = &.{ "Escape", "Backspace" }, .buttons = &.{ "east", "back" }, .description = "Join screen: give your seat back" },
    };

    /// The prefix the six above share. A project that declares its own `input`
    /// still gets whichever of them it did not name (`ensureUiActions`).
    pub const ui_prefix = "ui_";
};

/// **Whether a menu needs this action** to be opened, walked and closed: the
/// `ui_` ones and `pause`. A screen with the input leaves them alone, no
/// context takes their buttons, and a player's own controls never change them.
pub fn isMenuAction(name: []const u8) bool {
    return std.mem.startsWith(u8, name, defaults.ui_prefix) or std.mem.eql(u8, name, "pause");
}

/// **Whose an action is by its name** where several share a keyboard: 2 for
/// `p2_jump`, null for a name that says nobody's.
pub fn seatInName(name: []const u8) ?u8 {
    if (name.len < 4 or name[0] != 'p' or name[2] != '_') return null;
    return if (name[1] >= '1' and name[1] <= '8') name[1] - '0' else null;
}

/// **Add the `ui_` actions a project's own map does not name.** A file that
/// declares `input` replaces the defaults (docs/PROJECT_FORMAT.md), and that
/// is right for the game's own verbs — but a project that never heard of
/// Phase 11 would then have no way to reach a menu at all, by keyboard or by
/// pad. So the six navigation actions are added when they are missing, and
/// left exactly as written when they are not.
pub fn ensureUiActions(map: *ActionMap, allocator: std.mem.Allocator) error{OutOfMemory}!void {
    for (defaults.table) |row| {
        if (!std.mem.startsWith(u8, row.name, defaults.ui_prefix)) continue;
        if (map.find(row.name) != null) continue;
        const action = try map.ensure(allocator, row.name) orelse continue;
        action.kind = row.kind;
        action.dead_zone = row.dead_zone;
        action.setDescription(row.description);
        for (row.keys) |name| _ = action.bind(.key, name, 1);
        for (row.negative_keys) |name| _ = action.bind(.key, name, -1);
        for (row.mouse) |name| _ = action.bind(.mouse, name, 1);
        for (row.buttons) |name| _ = action.bind(.button, name, 1);
        for (row.negative_buttons) |name| _ = action.bind(.button, name, -1);
        for (row.axes) |name| _ = bindAxis(action, name);
    }
}

/// A fresh copy of the default map.
pub fn builtin() ActionMap {
    var map = ActionMap{};
    for (defaults.table) |row| {
        // Fewer than `inline_actions`: nothing to allocate.
        const action = (map.ensureOn(null, row.name) catch unreachable) orelse continue;
        action.kind = row.kind;
        action.dead_zone = row.dead_zone;
        action.setDescription(row.description);
        for (row.keys) |name| _ = action.bind(.key, name, 1);
        for (row.negative_keys) |name| _ = action.bind(.key, name, -1);
        for (row.mouse) |name| _ = action.bind(.mouse, name, 1);
        for (row.buttons) |name| _ = action.bind(.button, name, 1);
        for (row.negative_buttons) |name| _ = action.bind(.button, name, -1);
        for (row.axes) |name| _ = bindAxis(action, name);
    }
    return map;
}

/// The one map used when nobody has a session (a bare `InjectedInput`, a
/// scripting test). Comptime-built so it costs nothing at run time.
pub const builtin_map: ActionMap = blk: {
    // Each `ensure` compares names case-insensitively against every row
    // before it: past Zig's default 1000 branches at 22 rows.
    @setEvalBranchQuota(20_000);
    break :blk builtin();
};

/// Bind an axis, reading a leading `-` as "this end is the negative one".
pub fn bindAxis(action: *Action, name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '-') return action.bind(.axis, name[1..], -1);
    if (name[0] == '+') return action.bind(.axis, name[1..], 1);
    return action.bind(.axis, name, 1);
}

// ─── Reading it out of project.json ────────────────────────────────────────

/// What one action looks like in `project.json`. Every field is optional; an
/// action that lists nothing is valid and simply never fires (which `check`
/// says out loud).
pub const ActionJson = struct {
    kind: ?[]const u8 = null,
    keys: ?[]const []const u8 = null,
    negative_keys: ?[]const []const u8 = null,
    mouse: ?[]const []const u8 = null,
    buttons: ?[]const []const u8 = null,
    negative_buttons: ?[]const []const u8 = null,
    axes: ?[]const []const u8 = null,
    dead_zone: ?f32 = null,
    invert: ?bool = null,
    scale: ?f32 = null,
    description: ?[]const u8 = null,
};

/// The key inside `"input"` that is the rumble switch rather than an action.
/// It is reserved: an action may not be called `haptics`.
pub const haptics_key = "haptics";

/// The key inside `"input"` that is the number of people at this machine;
/// reserved like `haptics`.
pub const local_players_key = "local_players";

/// The join screen's switch and its minimum; reserved like `haptics`.
pub const join_screen_key = "join_screen";
pub const join_minimum_key = "join_minimum";

/// The most people one machine may have playing.
pub const max_local_players: u8 = 8;

/// The contexts (docs/PROJECT_FORMAT.md -> "Contexts"). A LIST: an action is
/// always an object, so a map that already had an action of this name keeps it.
pub const contexts_key = "contexts";

/// Which actions a player of this game has (docs/PROJECT_FORMAT.md -> "The
/// player's controls"). Never an object, for the same reason.
pub const controls_key = "controls";
/// The most of them a list names: a file with more is not a game's.
pub const max_controls: usize = 512;

/// The keyboard's hands and what takes a seat on the join screen; reserved
/// like `haptics`.
pub const keyboard_hands_key = "keyboard_hands";
pub const join_actions_key = "join_actions";
/// The most hands one keyboard is split into, and a hand's longest prefix.
pub const max_hands: usize = 4;
pub const max_prefix_len: usize = 15;
/// The most actions a game names as taking a seat.
pub const max_join_actions: usize = 8;
/// **What takes a seat when a game names nothing**: the confirm buttons — A
/// (Cross), Start, Enter, Space, a click or a tap. Never B or Esc.
pub const default_join_actions = [_][]const u8{ "ui_accept", "ui_join_start" };

/// A short name kept in place, so a map stays a plain value.
pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: u8 = 0,

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn set(self: *@This(), text: []const u8) void {
            const length = @min(text.len, capacity);
            self.bytes = @splat(0);
            @memcpy(self.bytes[0..length], text[0..length]);
            self.len = @intCast(length);
        }
    };
}

/// The list `input.controls` beside what it says of each action.
pub const Controls = struct {
    /// There is one, so an action it does not name is not the player's.
    given: bool = false,
    /// It was there and was no list of names; every action stands as it says.
    invalid: bool = false,
    /// The first name in it that no action has (`zigame check` says it).
    unknown: Text(max_name_len) = .{},
};

/// One hand of the keyboard (`input.keyboard_hands`): its actions' prefix,
/// and what the join screen calls it (empty: `ActionMap.handName`'s default).
pub const Hand = struct {
    prefix: Text(max_prefix_len) = .{},
    name: Text(max_name_len) = .{},
};

/// Whether `name` is one of the keys inside `"input"` that are not actions.
pub fn isReservedKey(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, haptics_key) or std.ascii.eqlIgnoreCase(name, local_players_key) or
        std.ascii.eqlIgnoreCase(name, join_screen_key) or std.ascii.eqlIgnoreCase(name, join_minimum_key) or
        std.ascii.eqlIgnoreCase(name, keyboard_hands_key) or std.ascii.eqlIgnoreCase(name, join_actions_key);
}

/// Whether `name` is exactly one of them (the reader's own test).
fn isSettingKey(name: []const u8) bool {
    return std.mem.eql(u8, name, haptics_key) or std.mem.eql(u8, name, local_players_key) or
        std.mem.eql(u8, name, join_screen_key) or std.mem.eql(u8, name, join_minimum_key) or
        std.mem.eql(u8, name, keyboard_hands_key) or std.mem.eql(u8, name, join_actions_key);
}

/// Whether this row of `input` is its list of contexts and not an action.
fn isContexts(name: []const u8, value: std.json.Value) bool {
    return value == .array and std.mem.eql(u8, name, contexts_key);
}

/// Whether this row of `input` is the list of the player's controls.
fn isControls(name: []const u8, value: std.json.Value) bool {
    return value != .object and std.mem.eql(u8, name, controls_key);
}

/// **`input.controls` into `map`**, whose actions are all there: what it does
/// not name is not the player's. False for what is no list of names, and then
/// nothing changes.
fn readControls(map: *ActionMap, value: std.json.Value) bool {
    if (value != .array or value.array.items.len > max_controls) return false;
    for (value.array.items) |item| {
        if (item != .string or item.string.len == 0 or item.string.len > max_name_len) return false;
    }
    map.controls = .{ .given = true };
    for (value.array.items) |item| {
        if (map.find(item.string) == null and map.controls.unknown.len == 0) map.controls.unknown.set(item.string);
    }
    for (map.sliceMut()) |*action| {
        // The menus' own are never one of them, named or not.
        if (isMenuAction(action.getName())) continue;
        const named = for (value.array.items) |item| {
            if (std.ascii.eqlIgnoreCase(item.string, action.getName())) break true;
        } else false;
        action.player = action.player and named;
    }
    return true;
}

/// **The doors' list of the player's controls** (`set_input_map`): none makes
/// every action one again. The first name no action has, and the map as it
/// was, or null when all is well.
pub fn setControls(map: *ActionMap, names: []const []const u8) ?[]const u8 {
    for (names) |name| if (map.find(name) == null) return name;
    map.controls = .{ .given = names.len > 0 };
    for (map.sliceMut()) |*action| {
        if (isMenuAction(action.getName())) continue;
        action.player = names.len == 0 or for (names) |name| {
            if (std.ascii.eqlIgnoreCase(name, action.getName())) break true;
        } else false;
    }
    return null;
}

/// **A setting the project uses that an action is called like too**, or null:
/// `input` has room for one of the two, so a door refuses the second. (Alone,
/// such an action is as good as any: `contexts` was a name before it was a
/// setting.)
pub fn sharedName(map: *const ActionMap) ?[]const u8 {
    const settings = [_]struct { name: []const u8, used: bool }{
        .{ .name = contexts_key, .used = map.contexts.count > 0 },
        .{ .name = controls_key, .used = map.controls.given },
        .{ .name = pad_settings.rumbles_key, .used = map.pads.rumbles.count > 0 },
        .{ .name = pad_settings.lights_key, .used = map.pads.lights.count > 0 },
        .{ .name = pad_settings.lost_controller_key, .used = map.pads.lost != .go_on },
        .{ .name = pad_settings.drop_in_key, .used = map.pads.drop_in },
    };
    for (settings) |setting| {
        if (!setting.used) continue;
        const action = map.find(setting.name) orelse continue;
        // `Lights` beside `lights` is another name to a JSON file.
        if (std.mem.eql(u8, action.getName(), setting.name)) return setting.name;
    }
    return null;
}

/// **`input.keyboard_hands` into `map`**: each a prefix (`"p1_"`) or `{"prefix":
/// "p1_", "name": "WASD"}`. False when any entry cannot be a hand (none, too
/// long, twice, past `max_hands`); the others are kept.
pub fn readHands(map: *ActionMap, value: std.json.Value) bool {
    map.hand_count = 0;
    const list = switch (value) {
        .array => |array| array,
        else => return false,
    };
    var valid = true;
    for (list.items) |item| {
        var prefix: []const u8 = "";
        var name: []const u8 = "";
        switch (item) {
            .string => |text| prefix = text,
            .object => |object| {
                if (object.get("prefix")) |found| switch (found) {
                    .string => |text| prefix = text,
                    else => {},
                };
                if (object.get("name")) |found| switch (found) {
                    .string => |text| name = text,
                    else => valid = false,
                };
            },
            else => {},
        }
        const known = for (map.hands[0..map.hand_count]) |*hand| {
            if (std.ascii.eqlIgnoreCase(hand.prefix.slice(), prefix)) break true;
        } else false;
        if (prefix.len == 0 or prefix.len > max_prefix_len or name.len > max_name_len or known or map.hand_count == max_hands) {
            valid = false;
            continue;
        }
        const hand = &map.hands[map.hand_count];
        hand.* = .{};
        hand.prefix.set(prefix);
        hand.name.set(name);
        map.hand_count += 1;
    }
    return valid;
}

/// **`input.join_actions` into `map`**: 1 to `max_join_actions` names. False
/// (and the defaults) for anything else.
pub fn readJoinActions(map: *ActionMap, value: std.json.Value) bool {
    map.join_action_count = 0;
    const list = switch (value) {
        .array => |array| array,
        else => return false,
    };
    if (list.items.len == 0 or list.items.len > max_join_actions) return false;
    for (list.items) |item| {
        const name = switch (item) {
            .string => |text| text,
            else => "",
        };
        if (name.len == 0 or name.len > max_name_len) {
            map.join_action_count = 0;
            return false;
        }
        map.join_actions[map.join_action_count].set(name);
        map.join_action_count += 1;
    }
    return true;
}

/// **The doors' hands** (`set_input_map`): `prefixes` split the keyboard (none:
/// it is whole again), each called by `names` in the same order where given
/// (else "Left hand", "Right hand"). False, and the map as it was, for more
/// than `max_hands`, a prefix of 0 or more than `max_prefix_len` letters, the
/// same prefix twice, or a name too long.
pub fn setHands(map: *ActionMap, prefixes: []const []const u8, names: []const []const u8) bool {
    if (prefixes.len > max_hands or names.len > prefixes.len) return false;
    for (prefixes, 0..) |prefix, index| {
        if (prefix.len == 0 or prefix.len > max_prefix_len) return false;
        for (prefixes[0..index]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier, prefix)) return false;
        }
    }
    for (names) |name| {
        if (name.len > max_name_len) return false;
    }
    for (prefixes, 0..) |prefix, index| {
        map.hands[index] = .{};
        map.hands[index].prefix.set(prefix);
        if (index < names.len) map.hands[index].name.set(names[index]);
    }
    map.hand_count = prefixes.len;
    map.hands_invalid = false;
    return true;
}

/// **The doors' join actions** (`set_input_map`): none puts the defaults
/// back. False, and the map as it was, for more than `max_join_actions` or a
/// name of 0 or more than `max_name_len` letters.
pub fn setJoinActions(map: *ActionMap, names: []const []const u8) bool {
    if (names.len > max_join_actions) return false;
    for (names) |name| {
        if (name.len == 0 or name.len > max_name_len) return false;
    }
    for (names, 0..) |name, index| map.join_actions[index].set(name);
    map.join_action_count = names.len;
    map.join_actions_invalid = false;
    return true;
}

/// The whole of `project.json` this reader cares about. Everything else is
/// ignored, exactly like the collision and audio readers next door: the map is
/// not part of the project layer's contract yet, and `Manifest` ignores what it
/// does not know, so the readers coexist. `input` is read as a plain JSON
/// object because one of its keys (`haptics`) is a flag, not an action.
const ManifestInput = struct {
    input: ?std.json.Value = null,
};

pub const ParseError = error{
    /// The file is not JSON, or `input` is not an object of actions.
    Malformed,
    OutOfMemory,
};

/// Build a map from `project.json` text. A file with no `"input"` gives the
/// defaults; a file that declares actions REPLACES them, so a project that
/// wants the standard vocabulary plus one more spells all of it (which is what
/// makes the file the truth rather than a patch on a hidden table).
pub fn fromManifestJson(allocator: std.mem.Allocator, text: []const u8) ParseError!ActionMap {
    var parsed = std.json.parseFromSlice(ManifestInput, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    defer parsed.deinit();
    const declared_value = parsed.value.input orelse return builtin();
    const declared = switch (declared_value) {
        .object => |object| object,
        .null => return builtin(),
        else => return error.Malformed,
    };

    // The switch first: it is not an action, and a file that declares ONLY
    // the switch still gets the default actions (it declared none).
    var haptics = true;
    var haptics_invalid = false;
    var local_players: u8 = 1;
    var local_players_invalid = false;
    var join_screen = true;
    var join_screen_invalid = false;
    var join_minimum: u8 = 1;
    var join_minimum_invalid = false;
    var hands_value: ?std.json.Value = null;
    var join_actions_value: ?std.json.Value = null;
    var contexts_value: ?std.json.Value = null;
    var controls_value: ?std.json.Value = null;
    var pads: pad_settings.PadSettings = .{};
    var actions_declared: usize = 0;
    var scan = declared.iterator();
    while (scan.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, haptics_key)) {
            switch (entry.value_ptr.*) {
                .bool => |flag| haptics = flag,
                else => haptics_invalid = true,
            }
        } else if (std.mem.eql(u8, entry.key_ptr.*, local_players_key)) {
            switch (entry.value_ptr.*) {
                .integer => |players| if (players >= 1 and players <= max_local_players) {
                    local_players = @intCast(players);
                } else {
                    local_players_invalid = true;
                },
                else => local_players_invalid = true,
            }
        } else if (std.mem.eql(u8, entry.key_ptr.*, join_screen_key)) {
            switch (entry.value_ptr.*) {
                .bool => |flag| join_screen = flag,
                else => join_screen_invalid = true,
            }
        } else if (std.mem.eql(u8, entry.key_ptr.*, join_minimum_key)) {
            switch (entry.value_ptr.*) {
                .integer => |seats| if (seats >= 1 and seats <= max_local_players) {
                    join_minimum = @intCast(seats);
                } else {
                    join_minimum_invalid = true;
                },
                else => join_minimum_invalid = true,
            }
        } else if (std.mem.eql(u8, entry.key_ptr.*, keyboard_hands_key)) {
            hands_value = entry.value_ptr.*;
        } else if (std.mem.eql(u8, entry.key_ptr.*, join_actions_key)) {
            join_actions_value = entry.value_ptr.*;
        } else if (isContexts(entry.key_ptr.*, entry.value_ptr.*)) {
            contexts_value = entry.value_ptr.*;
        } else if (isControls(entry.key_ptr.*, entry.value_ptr.*)) {
            controls_value = entry.value_ptr.*;
        } else if (pad_settings.PadSettings.has(entry.key_ptr.*, entry.value_ptr.*)) {
            pads.read(entry.key_ptr.*, entry.value_ptr.*);
        } else {
            actions_declared += 1;
        }
    }

    var map = if (actions_declared == 0) builtin() else ActionMap{};
    errdefer map.deinit();
    map.haptics = haptics;
    map.haptics_invalid = haptics_invalid;
    map.local_players = local_players;
    map.local_players_invalid = local_players_invalid;
    map.join_screen = join_screen;
    map.join_screen_invalid = join_screen_invalid;
    map.join_minimum = join_minimum;
    map.join_minimum_invalid = join_minimum_invalid;
    map.pads = pads;
    if (hands_value) |found| map.hands_invalid = !readHands(&map, found);
    if (join_actions_value) |found| map.join_actions_invalid = !readJoinActions(&map, found);
    // Before the actions, which name them.
    if (contexts_value) |found| {
        const valid = action_context.read(&map.contexts, found.array.items);
        map.contexts.invalid = !valid;
    }
    if (actions_declared == 0) {
        if (controls_value) |found| map.controls.invalid = !readControls(&map, found);
        return map;
    }

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var iter = declared.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        if (isSettingKey(name) or isContexts(name, entry.value_ptr.*) or isControls(name, entry.value_ptr.*) or pad_settings.PadSettings.has(name, entry.value_ptr.*)) continue;
        const row = std.json.parseFromValueLeaky(ActionJson, arena_state.allocator(), entry.value_ptr.*, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        const action = try map.ensure(allocator, name) orelse continue;
        applyJson(action, row);
        action_extras.read(&map, action, entry.value_ptr.*);
    }
    // …and the six a menu needs, if the file did not name them.
    try ensureUiActions(&map, allocator);
    if (controls_value) |found| map.controls.invalid = !readControls(&map, found);
    return map;
}

/// Write one JSON action's fields onto `action` (only the ones it names, so a
/// partial edit is a partial edit).
pub fn applyJson(action: *Action, row: ActionJson) void {
    if (row.kind) |text| {
        action.kind = if (std.ascii.eqlIgnoreCase(text, "axis")) .axis else .digital;
    }
    if (row.dead_zone) |zone| action.dead_zone = zone;
    if (row.invert) |flag| action.invert = flag;
    if (row.scale) |value| action.scale = value;
    if (row.description) |text| action.setDescription(text);
    if (row.keys) |names| {
        action.clearSource(.key, 1);
        for (names) |name| _ = action.bind(.key, name, 1);
    }
    if (row.negative_keys) |names| {
        action.clearSource(.key, -1);
        for (names) |name| _ = action.bind(.key, name, -1);
    }
    if (row.mouse) |names| {
        action.clearSource(.mouse, 1);
        for (names) |name| {
            var buffer: [max_binding_len]u8 = undefined;
            _ = action.bind(.mouse, mouseChord(&buffer, name), 1);
        }
    }
    if (row.buttons) |names| {
        action.clearSource(.button, 1);
        for (names) |name| _ = action.bind(.button, name, 1);
    }
    if (row.negative_buttons) |names| {
        action.clearSource(.button, -1);
        for (names) |name| _ = action.bind(.button, name, -1);
    }
    if (row.axes) |names| {
        action.clearSource(.axis, 1);
        action.clearSource(.axis, -1);
        for (names) |name| _ = bindAxis(action, name);
    }
}

/// `"left"` / `"1"` / `"Mouse1"` all mean the same button; the map stores the
/// canonical `MouseN` the hosts and the injector report.
pub fn mouseName(text: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(text, "left") or std.mem.eql(u8, text, "1")) return "Mouse1";
    if (std.ascii.eqlIgnoreCase(text, "right") or std.mem.eql(u8, text, "2")) return "Mouse2";
    if (std.ascii.eqlIgnoreCase(text, "middle") or std.mem.eql(u8, text, "3")) return "Mouse3";
    return text;
}

/// `mouseName` of a chord's last input, the ones held as they are written
/// (`Left Ctrl+left`: the left button with Left Ctrl held).
pub fn mouseChord(buffer: []u8, text: []const u8) []const u8 {
    const plus = std.mem.lastIndexOfScalar(u8, text, '+') orelse return mouseName(text);
    const last = mouseName(std.mem.trim(u8, text[plus + 1 ..], " "));
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ text[0 .. plus + 1], last }) catch text;
}

// ─── The raw vocabulary a host reports ─────────────────────────────────────

/// Gamepad axes, as SDL names them and as a binding spells them.
pub const gamepad_axes = [_][]const u8{ "leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger" };

/// Pointer axes a host may report: the per-frame mouse movement, in pixels
/// scaled to roughly `-1 … 1`, which is what a first-person `LookX` reads.
pub const pointer_axes = [_][]const u8{ "mousedx", "mousedy" };

/// How the controller turns, on one that feels it (`runtime/gyro.zig`).
pub const motion_axes = [_][]const u8{ gyro.x_axis, gyro.y_axis };

/// Gamepad buttons, as SDL names them (`south` is A on Xbox, Cross on
/// PlayStation — the map speaks position, not vendor). Every controller has the
/// first row of them; the last six are the extra ones some have: the small one
/// that shares, mutes or captures, the paddles under the hands (1 and 3 right,
/// 2 and 4 left, the upper pair first) and a touchpad that clicks.
pub const gamepad_buttons = [_][]const u8{
    "south",      "east",         "west",          "north",
    "back",       "guide",        "start",         "leftstick",
    "rightstick", "leftshoulder", "rightshoulder", "dpup",
    "dpdown",     "dpleft",       "dpright",       "misc1",
    "paddle1",    "paddle2",      "paddle3",       "paddle4",
    "touchpad",
};
/// The same in a sentence, for a refusal that lists them.
pub const gamepad_button_list = names: {
    var text: []const u8 = "";
    for (gamepad_buttons, 0..) |name, index| text = text ++ (if (index == 0) "" else ", ") ++ name;
    break :names text;
};

/// Whether `name` is an axis this engine reports (a `-` prefix is stripped).
pub fn isKnownAxis(name: []const u8) bool {
    const bare = if (name.len > 0 and (name[0] == '-' or name[0] == '+')) name[1..] else name;
    for (gamepad_axes) |known| {
        if (std.ascii.eqlIgnoreCase(known, bare)) return true;
    }
    for (pointer_axes ++ motion_axes) |known| {
        if (std.ascii.eqlIgnoreCase(known, bare)) return true;
    }
    return false;
}

/// Whether `name` is a gamepad button this engine reports.
pub fn isKnownButton(name: []const u8) bool {
    for (gamepad_buttons) |known| {
        if (std.ascii.eqlIgnoreCase(known, name)) return true;
    }
    return false;
}

/// Whether `name` is one of the three mouse buttons.
pub fn isKnownMouse(name: []const u8) bool {
    const canonical = mouseName(name);
    return std.mem.eql(u8, canonical, "Mouse1") or
        std.mem.eql(u8, canonical, "Mouse2") or
        std.mem.eql(u8, canonical, "Mouse3");
}

test {
    _ = @import("action_map_tests.zig");
}
