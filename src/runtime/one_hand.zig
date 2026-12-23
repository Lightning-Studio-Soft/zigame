//! **The whole game in one hand** (docs/CONTROLS.md → "One hand"): every
//! control of a map on one side of the controller, and on one side of the
//! keyboard. A player's own setting (`one_hand`).
//!
//! **A controller** has half as many buttons on one side as a game may want,
//! so there are two layers. In the first the stick moves and the buttons do
//! what a right hand does; in the second it looks and they do the rest. A tap
//! of the stick goes from one to the other. A button nobody wants in a layer
//! keeps what the other one has there, and what still has no place takes a
//! free one: a small game has all its buttons in both layers, and one that
//! never looks around has no second layer.
//!
//! The way from two hands to one is the same for every action, so what a
//! player changed on their page stays what they changed (`Plan.imageOf` is
//! what the page shows, `Plan.originOf` what a press on it means).
//!
//! **A keyboard** has room for everything on either side: each action gets one
//! more key there, the nearest that nobody has, and keeps those it had.
//!
//! Pure, and in the map's own order, so every machine, a match and a replay
//! make the same of it. Which layer is on is the session's (`ops/player_ops.zig`).
const std = @import("std");
const action_map = @import("action_map.zig");
const action_shape = @import("action_shape.zig");
const player_options = @import("player_options.zig");
const player_settings = @import("player_settings.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;

/// The words of the option `one_hand`, in its order.
pub const Hand = enum(u2) { off, left, right };

pub fn handOf(options: *const player_options.Values) Hand {
    return std.enums.fromInt(Hand, @as(u8, @intFromFloat(options.get(.one_hand)))) orelse .off;
}

/// Which half of the game the side does.
pub const Layer = enum(u1) {
    /// Moving, and the buttons of a right hand.
    first,
    /// Looking, and the buttons of a left hand.
    second,

    pub fn other(self: Layer) Layer {
        return if (self == .first) .second else .first;
    }
};

// ─── The controller ────────────────────────────────────────────────────────

/// What a side has: six buttons, the small one at the middle, the stick's two
/// axes and its press.
const slots = 10;
/// The first ones, which are one as good as another.
const buttons = 6;
const small = 6;
const across = 7;
const along = 8;
const press = 9;

/// The slots of each side, the best to reach first: the finger's two, which
/// never leaves them, then the thumb's four.
fn sideOf(hand: Hand) *const [slots][]const u8 {
    return if (hand == .right)
        &.{ "rightshoulder", "righttrigger", "south", "east", "west", "north", "start", "rightx", "righty", "rightstick" }
    else
        &.{ "leftshoulder", "lefttrigger", "dpdown", "dpright", "dpleft", "dpup", "back", "leftx", "lefty", "leftstick" };
}

/// What a slot does in each layer, in the two-handed game's names. The button
/// every game means first is under the finger.
const jobs = [2][slots][]const u8{
    .{ "south", "righttrigger", "rightshoulder", "east", "west", "north", "start", "leftx", "lefty", "leftstick" },
    .{ "leftshoulder", "lefttrigger", "dpdown", "dpright", "dpleft", "dpup", "back", "rightx", "righty", "rightstick" },
};

/// Who takes a free button of the other layer first: firing and aiming before
/// the rest. Pausing takes nobody's.
const urgency = [2][]const u8{ &.{ 1, 0, 4, 2, 3, 5, press }, &.{ 1, 0, 5, 3, 4, 2, small, press } };

/// A direction of the pad and the push of the stick that is the same.
const directions = [_]struct { name: []const u8, axis: []const u8, slot: u8, sign: i8 }{
    .{ .name = "dpleft", .axis = "leftx", .slot = across, .sign = -1 },
    .{ .name = "dpright", .axis = "leftx", .slot = across, .sign = 1 },
    .{ .name = "dpup", .axis = "lefty", .slot = along, .sign = -1 },
    .{ .name = "dpdown", .axis = "lefty", .slot = along, .sign = 1 },
};

/// Where each job is in one layer, or null.
const Places = [2][slots]?u8;

/// **Where every input of a two-handed game is on one side of the controller.**
pub const Plan = struct {
    hand: Hand,
    /// Of `jobs`: what this game does at all.
    used: [2][slots]bool = @splat(@splat(false)),
    /// Of `directions`: the ones that walk, so the stick does them too.
    walks: [directions.len]bool = @splat(false),
    places: [2]Places = undefined,
    /// Whether the side is too small for all of it at once, so that the stick
    /// turns to the other half.
    turns: bool = false,

    /// For `map`, which is the two-handed one.
    pub fn of(map: *const ActionMap, hand: Hand) Plan {
        var plan: Plan = .{ .hand = hand };
        plan.findWalking(map);
        for (map.slice()) |*action| {
            // One side is small: no place for what is no control of the player's.
            if (isMenus(action) or !action.player) continue;
            for (action.slice()) |*binding| {
                if (binding.source != .button and binding.source != .axis) continue;
                if (!binding.isChord()) if (directionOf(binding.main())) |way| if (plan.walks[way]) {
                    plan.used[0][directions[way].slot] = true;
                    continue;
                };
                for (0..binding.cut_count) |index| plan.use(binding.held(index));
                plan.use(binding.main());
            }
        }
        for (&plan.places, [_]Layer{ .first, .second }) |*places, layer| places.* = plan.deal(layer);
        for (plan.used, plan.places[0]) |used, places| {
            for (used, places) |wanted, place| if (wanted and place == null) {
                plan.turns = true;
            };
        }
        return plan;
    }

    /// The directions that walk: those of an action that is on the left stick
    /// or shares a key with one that is, or all of them in a game that leaves
    /// that stick alone.
    fn findWalking(self: *Plan, map: *const ActionMap) void {
        var pushed = false;
        for (map.slice()) |*action| {
            if (isMenus(action) or !onStick(action)) continue;
            pushed = true;
            for (map.slice()) |*other| {
                if (isMenus(other) or other != action and !shareKey(action, other)) continue;
                for (other.slice()) |*binding| if (directionOf(binding.main())) |way| {
                    self.walks[way] = true;
                };
            }
        }
        if (!pushed) self.walks = @splat(true);
    }

    fn use(self: *Plan, name: []const u8) void {
        const job = jobOf(name) orelse return;
        self.used[@backingInt(job.layer)][job.slot] = true;
    }

    /// Its own jobs first, each on its slot; what the other layer has on the
    /// slots left over; then what has no place yet, wherever one is free.
    fn deal(self: *const Plan, layer: Layer) Places {
        var places: Places = @splat(@splat(null));
        var taken: [slots]bool = @splat(false);
        for ([_]Layer{ layer, layer.other() }) |whose| {
            for (self.used[@backingInt(whose)], &places[@backingInt(whose)], &taken, 0..) |wanted, *place, *busy, slot| {
                if (!wanted or busy.*) continue;
                place.* = @intCast(slot);
                busy.* = true;
            }
        }
        const other = @backingInt(layer.other());
        for (urgency[other]) |slot| {
            if (!self.used[other][slot] or places[other][slot] != null) continue;
            const free = for (taken[0..buttons], 0..) |busy, at| {
                if (!busy) break at;
            } else break;
            places[other][slot] = @intCast(free);
            taken[free] = true;
        }
        return places;
    }

    /// What is pressed for the input `name` in `layer`: null where it has no
    /// place, `name` itself for what is on neither side (the paddles).
    fn pressedFor(self: *const Plan, name: []const u8, layer: Layer) ?[]const u8 {
        const job = jobOf(name) orelse return name;
        const slot = self.places[@backingInt(layer)][@backingInt(job.layer)][job.slot] orelse return null;
        // A tap of the stick is for turning: kept down it is the game's.
        if (slot == press and self.turns) return if (self.hand == .right) action_shape.held_sticks[1].name else action_shape.held_sticks[0].name;
        return sideOf(self.hand)[slot];
    }

    /// `binding` as it is pressed in `layer`, or null where it is not there.
    fn moved(self: *const Plan, binding: *const Binding, layer: Layer) ?Binding {
        if (!binding.isChord()) if (directionOf(binding.main())) |way| if (self.walks[way]) {
            const row = &directions[way];
            const axis = self.pressedFor(row.axis, layer) orelse return null;
            return Binding.init(.axis, axis, binding.sign * row.sign);
        };
        var name: std.ArrayList(u8) = .empty;
        var buffer: [action_map.max_binding_len]u8 = undefined;
        name = .initBuffer(&buffer);
        for (0..binding.cut_count) |index| {
            name.appendSliceBounded(self.pressedFor(binding.held(index), layer) orelse return null) catch return null;
            name.appendBounded('+') catch return null;
        }
        const last = self.pressedFor(binding.main(), layer) orelse return null;
        name.appendSliceBounded(last) catch return null;
        return Binding.init(if (action_map.isKnownAxis(last)) .axis else .button, name.items, binding.sign);
    }

    /// What a page shows for an input of the two-handed game.
    pub const Image = struct {
        binding: Binding,
        /// It is in the second layer: a tap of the stick comes first.
        turned: bool = false,
    };

    /// **What a player presses for `binding`**, from the layer play begins in.
    pub fn imageOf(self: *const Plan, binding: *const Binding) Image {
        if (binding.source != .button and binding.source != .axis) return .{ .binding = binding.* };
        if (self.moved(binding, .first)) |here| return .{ .binding = here };
        if (self.moved(binding, .second)) |there| return .{ .binding = there, .turned = true };
        return .{ .binding = binding.* };
    }

    /// **What a press on this side means** in the two-handed game: the left
    /// shoulder is its A. A press of the other side means itself.
    pub fn originOf(self: *const Plan, binding: *const Binding) Binding {
        if (binding.isChord() or (binding.source != .button and binding.source != .axis)) return binding.*;
        const pressed = for (sideOf(self.hand), 0..) |name, slot| {
            if (std.ascii.eqlIgnoreCase(name, binding.main())) break slot;
        } else return binding.*;
        const job = for (self.places[0], jobs) |places, names| {
            const found = for (places, names) |place, name| {
                if (place != null and place.? == pressed) break name;
            } else continue;
            break found;
        } else jobs[0][pressed];
        return Binding.init(if (action_map.isKnownAxis(job)) .axis else .button, job, binding.sign) orelse binding.*;
    }

    /// The stick whose tap turns to the other half.
    pub fn stick(self: *const Plan) []const u8 {
        return sideOf(self.hand)[press];
    }
};

/// Whether the left stick is behind an action.
fn onStick(action: *const Action) bool {
    for (action.slice()) |*binding| {
        if (binding.source != .axis) continue;
        if (std.ascii.eqlIgnoreCase(binding.main(), "leftx") or std.ascii.eqlIgnoreCase(binding.main(), "lefty")) return true;
    }
    return false;
}

/// Whether two actions are on one key: `left` is a name for half of
/// `Horizontal`.
fn shareKey(one: *const Action, other: *const Action) bool {
    for (one.slice()) |*mine| {
        if (mine.source != .key) continue;
        for (other.slice()) |*theirs| {
            if (theirs.source == .key and std.ascii.eqlIgnoreCase(mine.getName(), theirs.getName())) return true;
        }
    }
    return false;
}

/// Which layer's which slot an input of the two-handed game is.
fn jobOf(name: []const u8) ?struct { layer: Layer, slot: u8 } {
    for (jobs, [_]Layer{ .first, .second }) |names, layer| {
        for (names, 0..) |known, slot| if (std.ascii.eqlIgnoreCase(known, name)) return .{ .layer = layer, .slot = @intCast(slot) };
    }
    return null;
}

fn directionOf(name: []const u8) ?usize {
    for (&directions, 0..) |*row, index| if (std.ascii.eqlIgnoreCase(row.name, name)) return index;
    return null;
}

/// A menu's own action, which must work whatever the layer: `pause` alone is
/// one of the game's buttons too.
fn isMenus(action: *const Action) bool {
    const name = action.getName();
    return action_map.isMenuAction(name) and !std.ascii.eqlIgnoreCase(name, "pause");
}

/// What a menu needs that is not on one of the sides.
const menus = [_]struct { hand: Hand, action: []const u8, source: action_map.Source, input: []const u8, sign: i8 = 1 }{
    .{ .hand = .left, .action = "ui_accept", .source = .button, .input = "leftshoulder" },
    .{ .hand = .left, .action = "ui_back", .source = .axis, .input = "lefttrigger" },
    .{ .hand = .left, .action = "ui_join_start", .source = .button, .input = "leftshoulder" },
    .{ .hand = .right, .action = "ui_up", .source = .axis, .input = "righty", .sign = -1 },
    .{ .hand = .right, .action = "ui_down", .source = .axis, .input = "righty" },
    .{ .hand = .right, .action = "ui_left", .source = .axis, .input = "rightx", .sign = -1 },
    .{ .hand = .right, .action = "ui_right", .source = .axis, .input = "rightx" },
};

/// **Every controller's input of `map` where one hand has it in `layer`.**
/// Those of the other layer have nothing on the controller here.
pub fn toPad(map: *ActionMap, plan: *const Plan, layer: Layer) void {
    for (0..map.count) |index| {
        const action = map.at(index);
        if (isMenus(action)) {
            for (&menus) |*row| {
                if (row.hand == plan.hand and std.ascii.eqlIgnoreCase(row.action, action.getName())) putFirst(action, &(Binding.init(row.source, row.input, row.sign) orelse continue));
            }
            continue;
        }
        var kept = action.*;
        kept.binding_count = 0;
        for (action.slice()) |*binding| {
            const ours = binding.source == .button or binding.source == .axis;
            const now = if (ours) plan.moved(binding, layer) orelse continue else binding.*;
            const again = for (kept.slice()) |*other| {
                if (other.source == now.source and other.sign == now.sign and std.ascii.eqlIgnoreCase(other.getName(), now.getName())) break true;
            } else false;
            if (again) continue;
            kept.bindings[kept.binding_count] = now;
            kept.binding_count += 1;
        }
        action.* = kept;
    }
}

/// `binding` before the others of `action`, once.
fn putFirst(action: *Action, binding: *const Binding) void {
    var count: usize = 0;
    for (action.slice()) |other| {
        if (other.source == binding.source and other.sign == binding.sign and std.ascii.eqlIgnoreCase(other.getName(), binding.getName())) continue;
        action.bindings[count] = other;
        count += 1;
    }
    // The last of a full list makes room: prompts and pages show the first.
    count = @min(count, action.bindings.len - 1);
    std.mem.copyBackwards(Binding, action.bindings[1 .. count + 1], action.bindings[0..count]);
    action.bindings[0] = binding.*;
    action.binding_count = @intCast(count + 1);
}

/// **The press of the stick, which is two things**: a tap turns to the other
/// half of the game, and kept down it is the game's own press of a stick.
pub const Stick = struct {
    layer: Layer = .first,
    /// Steps it has been down.
    steps: u16 = 0,

    /// How long a tap is at most, in seconds, before the player's own timing.
    const tap_seconds: f32 = 0.25;

    fn longest(timing: f32) u16 {
        return @intFromFloat(@round(tap_seconds * 60 * std.math.clamp(timing, 1, 4)));
    }

    /// One stepped frame; whether the other layer is on from now. `may_turn`
    /// is false while a menu has the input.
    pub fn step(self: *Stick, down: bool, may_turn: bool, timing: f32) bool {
        if (down) {
            self.steps +|= 1;
            return false;
        }
        const tapped = self.steps != 0 and self.steps <= longest(timing);
        self.steps = 0;
        if (!tapped or !may_turn) return false;
        self.layer = self.layer.other();
        return true;
    }

    pub fn isHeld(self: *const Stick, timing: f32) bool {
        return self.steps > longest(timing);
    }
};

// ─── The keyboard ──────────────────────────────────────────────────────────

/// The keys of the middle, which either hand reaches.
const middle = "5 6 T Y G H B N Space";
const left_keys = "` 1 2 3 4 Tab Q W E R A S D F Z X C V|Left Shift|Left Ctrl|Left Alt|Escape|F1 F2 F3 F4 F5 F6";
const right_keys = "7 8 9 0 - = U I O P [ ] \\ J K L ; ' M , . / Up Down Left Right Return Backspace Insert Delete Home End PageUp PageDown|Right Shift|Right Ctrl|Right Alt|F7 F8 F9 F10 F11 F12";

/// **The keys an action is given, the nearest first**, with the fingers on
/// W A S D, or on the arrows (and I J K L, which are one row up).
const left_order = "E Q F R C X Z V|Left Shift|Tab T G 1 2 3 4 5 B|Left Ctrl|H Y 6 `";
const right_order = "Right Shift|/ . , Return M|Right Ctrl|N ; ' P O U H Y Delete End PageDown Insert Home PageUp 0 9 8 7 - = [ ] \\ B";

/// The same place under the other hand.
const pairs = [_][2][]const u8{ .{ "Left Shift", "Right Shift" }, .{ "Left Ctrl", "Right Ctrl" } };

/// One way to go, and the keys for it in each cluster a hand has.
const Way = struct { sign: i8, upright: bool, wasd: []const u8, arrow: []const u8, ijkl: []const u8, tfgh: []const u8 };
const ways = [_]Way{
    .{ .sign = 1, .upright = true, .wasd = "W", .arrow = "Up", .ijkl = "I", .tfgh = "T" },
    .{ .sign = -1, .upright = false, .wasd = "A", .arrow = "Left", .ijkl = "J", .tfgh = "F" },
    .{ .sign = -1, .upright = true, .wasd = "S", .arrow = "Down", .ijkl = "K", .tfgh = "G" },
    .{ .sign = 1, .upright = false, .wasd = "D", .arrow = "Right", .ijkl = "L", .tfgh = "H" },
};

/// The keys of one of the lists above: words, or between bars where a name has
/// a space in it.
const Keys = struct {
    parts: std.mem.SplitIterator(u8, .scalar),
    words: std.mem.TokenIterator(u8, .scalar) = .{ .buffer = "", .delimiter = ' ', .index = 0 },

    fn of(list: []const u8) Keys {
        return .{ .parts = std.mem.splitScalar(u8, list, '|') };
    }

    fn next(self: *Keys) ?[]const u8 {
        while (true) {
            if (self.words.next()) |word| return word;
            const part = self.parts.next() orelse return null;
            if (isName(part)) return part;
            self.words = std.mem.tokenizeScalar(u8, part, ' ');
        }
    }

    fn isName(part: []const u8) bool {
        return std.mem.startsWith(u8, part, "Left ") or std.mem.startsWith(u8, part, "Right ");
    }

    fn has(list: []const u8, name: []const u8) bool {
        var keys: Keys = .of(list);
        while (keys.next()) |key| if (std.ascii.eqlIgnoreCase(key, name)) return true;
        return false;
    }
};

fn reaches(hand: Hand, name: []const u8) bool {
    return Keys.has(middle, name) or Keys.has(if (hand == .right) right_keys else left_keys, name);
}

/// Whether an action of `map` has the key already, a menu's own aside.
fn isTaken(map: *const ActionMap, name: []const u8) bool {
    for (map.slice()) |*action| {
        if (isMenus(action)) continue;
        for (action.slice()) |*binding| {
            if (binding.source != .key) continue;
            for (0..binding.cut_count) |index| if (std.ascii.eqlIgnoreCase(binding.held(index), name)) return true;
            if (std.ascii.eqlIgnoreCase(binding.main(), name)) return true;
        }
    }
    return false;
}

/// **One more key for everything `hand` cannot reach.** A list the player
/// changed is left as they have it. Which way an action goes decides first
/// (walking on the arrows, or on W A S D), then looking, then the rest in the
/// map's order.
pub fn toKeys(map: *ActionMap, hand: Hand, player: *const player_settings.Player) void {
    if (hand == .off or map.hand_count > 0) return;
    for ([_]enum { walking, looking, others }{ .walking, .looking, .others }) |round| {
        for (0..map.count) |index| {
            const action = map.at(index);
            if (isMenus(action) or action.trigger == .combo) continue;
            for ([_]bool{ false, true }) |negative| {
                if (negative and action.kind == .digital) continue;
                const list: player_settings.List = .of(.keyboard, negative);
                if (player.changeOf(action.getName())) |change| if (change.list(list) != null) continue;
                const sign: i8 = if (negative) -1 else 1;
                const now = player_settings.inputsOf(action, list);
                if (firstWithin(&now, hand)) |near| {
                    putFirst(action, &near);
                    continue;
                }
                const key = switch (round) {
                    .walking => wayOf(&now, map, hand) orelse continue,
                    .looking => lookOf(action, negative, map, hand) orelse continue,
                    .others => if (now.count == 0) continue else nearest(action, &now, map, hand) orelse continue,
                };
                putFirst(action, &(Binding.init(.key, key, sign) orelse continue));
            }
        }
    }
}

/// The first of `inputs` that is a key `hand` reaches, whole.
fn firstWithin(inputs: *const player_settings.Inputs, hand: Hand) ?Binding {
    outer: for (inputs.slice()) |*binding| {
        if (binding.source != .key or !reaches(hand, binding.main())) continue;
        for (0..binding.cut_count) |index| if (!reaches(hand, binding.held(index))) continue :outer;
        return binding.*;
    }
    return null;
}

/// For what is on a direction's key: the same direction under the hand.
fn wayOf(inputs: *const player_settings.Inputs, map: *const ActionMap, hand: Hand) ?[]const u8 {
    for (inputs.slice()) |*binding| {
        if (binding.source != .key or binding.isChord()) continue;
        for (&ways) |*way| {
            const own = [_][]const u8{ way.wasd, way.arrow, way.ijkl };
            const said = for (own) |key| {
                if (std.ascii.eqlIgnoreCase(key, binding.main())) break true;
            } else false;
            if (!said) continue;
            const wanted: [2][]const u8 = if (hand == .right) .{ way.arrow, way.ijkl } else .{ way.wasd, way.tfgh };
            for (wanted) |key| if (!isTaken(map, key)) return key;
        }
    }
    return null;
}

/// For what turns the view and is on no key: the four beside the ones that
/// walk.
fn lookOf(action: *const Action, negative: bool, map: *const ActionMap, hand: Hand) ?[]const u8 {
    if (!player_settings.isLook(action)) return null;
    const upright = player_settings.isVertical(action);
    // The stick and the mouse say which end is up, or right.
    const turned = for (action.slice()) |*binding| {
        if (binding.source == .axis) break (binding.sign < 0) != upright;
    } else false;
    const up_or_right = negative == turned;
    for (&ways) |*way| {
        if (way.upright != upright or (way.sign > 0) != up_or_right) continue;
        const wanted: [2][]const u8 = if (hand == .right) .{ way.ijkl, way.arrow } else .{ way.tfgh, way.wasd };
        for (wanted) |key| if (!isTaken(map, key)) return key;
    }
    return null;
}

/// For the rest: the same key under the other hand, or the nearest free one.
fn nearest(action: *const Action, inputs: *const player_settings.Inputs, map: *const ActionMap, hand: Hand) ?[]const u8 {
    // A key nobody hits on the way to another.
    if (hand == .right and std.ascii.eqlIgnoreCase(action.getName(), "pause") and !isTaken(map, "Backspace")) return "Backspace";
    for (inputs.slice()) |*binding| {
        if (binding.source != .key) continue;
        for (&pairs) |*pair| {
            const from, const to = if (hand == .right) .{ pair[0], pair[1] } else .{ pair[1], pair[0] };
            if (std.ascii.eqlIgnoreCase(binding.main(), from) and !isTaken(map, to)) return to;
        }
    }
    var keys: Keys = .of(if (hand == .right) right_order else left_order);
    while (keys.next()) |key| if (!isTaken(map, key)) return key;
    return null;
}

test {
    _ = @import("one_hand_tests.zig");
}
