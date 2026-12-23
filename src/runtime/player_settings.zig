//! **What a player changed for themselves** (docs/CONTROLS.md → "The player's
//! own settings"): the keys and buttons they gave the game's actions, and the
//! options of `player_options.zig`. One file beside the saves, a row for each
//! player at the machine, never in the project:
//!
//! ```json
//! {
//!   "zigame_player_settings": 1,
//!   "players": [
//!     { "controls": { "jump": { "keyboard": ["J", "Mouse2"], "pad": ["west"] },
//!                     "Horizontal": { "negative_keyboard": ["Q"] },
//!                     "sprint": { "once": true } },
//!       "options": { "look.mouse": 1.5, "colors": "deutan" } }
//!   ]
//! }
//! ```
//!
//! Only what differs from the project is in it, so a game that changes its own
//! map reaches everybody who left that action alone. `effective` makes the map
//! a player plays with: the project's own actions in the project's own order,
//! with other inputs behind them. Everything past the map (replays, the
//! network, scripts) reads actions, so it never knows.
//!
//! Pure: text in, text out. The session's side, which reads and writes the
//! file, is `ops/player_ops.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const action_map = @import("action_map.zig");
const gyro = @import("gyro.zig");
const json_depth = @import("../util/json_depth.zig");
const player_options = @import("player_options.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const Object = std.json.ObjectMap;
const Option = player_options.Option;
const Values = player_options.Values;

/// Beside the save slots. No slot can be called this: a slot's name has no
/// space (`save.slotIsValid`).
pub const file_name = "player settings.json";
/// The key that says what the file is, and its version.
pub const version_key = "zigame_player_settings";
pub const version: i64 = 1;
/// A file larger than this is not one of ours.
pub const max_bytes: usize = 256 * 1024;
/// The people one machine keeps settings for.
pub const max_players: usize = action_map.max_local_players;
/// Actions one player may have changed; a file with more is cut here.
pub const max_changes: usize = 1024;
/// The most inputs one list holds.
pub const max_inputs: usize = action_map.max_bindings;

/// **The four lists of an action a player can change**: what presses it (or
/// pushes an axis action's positive end) on the keyboard and mouse and on a
/// controller, and what pushes an axis action's other end.
pub const List = enum(u2) {
    keyboard,
    negative_keyboard,
    pad,
    negative_pad,

    pub fn of(device: Device, negative: bool) List {
        return switch (device) {
            .keyboard => if (negative) .negative_keyboard else .keyboard,
            .pad => if (negative) .negative_pad else .pad,
        };
    }

    pub fn side(self: List) Device {
        return switch (self) {
            .keyboard, .negative_keyboard => .keyboard,
            .pad, .negative_pad => .pad,
        };
    }

    pub fn isNegative(self: List) bool {
        return self == .negative_keyboard or self == .negative_pad;
    }

    fn bit(self: List) u4 {
        return @as(u4, 1) << @backingInt(self);
    }
};

/// The two things a person has their hands on.
pub const Device = enum { keyboard, pad };

/// Some inputs, in order: the first is the one a prompt shows.
pub const Inputs = struct {
    items: [max_inputs]Binding = @splat(.{}),
    count: u8 = 0,

    pub fn slice(self: *const Inputs) []const Binding {
        return self.items[0..self.count];
    }

    /// Add one, unless it is there already or there is no room.
    pub fn add(self: *Inputs, binding: Binding) void {
        if (self.count == self.items.len or self.has(&binding)) return;
        self.items[self.count] = binding;
        self.count += 1;
    }

    pub fn has(self: *const Inputs, binding: *const Binding) bool {
        for (self.slice()) |*item| if (sameInput(item, binding)) return true;
        return false;
    }

    /// Take `binding` out, the rest keep their order.
    pub fn drop(self: *Inputs, binding: *const Binding) void {
        var kept: u8 = 0;
        for (0..self.count) |index| {
            if (sameInput(&self.items[index], binding)) continue;
            self.items[kept] = self.items[index];
            kept += 1;
        }
        self.count = kept;
    }

    /// The same inputs in the same order.
    pub fn eql(self: *const Inputs, other: *const Inputs) bool {
        if (self.count != other.count) return false;
        for (self.slice(), other.slice()) |*mine, *theirs| if (!sameInput(mine, theirs)) return false;
        return true;
    }

    /// The same inputs in any order.
    pub fn sameSet(self: *const Inputs, other: *const Inputs) bool {
        if (self.count != other.count) return false;
        for (self.slice()) |*item| if (!other.has(item)) return false;
        return true;
    }
};

/// **Whether two bindings are the same press.** A stick has two directions, so
/// they count; a trigger has one, whichever end of an axis it pushes.
pub fn sameInput(one: *const Binding, other: *const Binding) bool {
    if (one.source != other.source) return false;
    if (!std.ascii.eqlIgnoreCase(one.getName(), other.getName())) return false;
    return one.source != .axis or isTrigger(one.main()) or one.sign == other.sign;
}

/// Whether the axis `name` goes one way only, so it can be a button.
pub fn isTrigger(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "lefttrigger") or std.ascii.eqlIgnoreCase(name, "righttrigger");
}

/// Whether `name` is half of a controller's stick.
pub fn isStick(name: []const u8) bool {
    for ([_][]const u8{ "leftx", "lefty", "rightx", "righty" }) |known| if (std.ascii.eqlIgnoreCase(name, known)) return true;
    return false;
}

/// **The list a binding of `action` belongs to**, or null for what is no press
/// at all: the stick behind an axis action, the mouse's motion.
pub fn listOf(action: *const Action, binding: *const Binding) ?List {
    return switch (binding.source) {
        .key, .mouse => .of(.keyboard, binding.sign < 0),
        .button => .of(.pad, binding.sign < 0),
        .axis => {
            const name = binding.main();
            if (isTrigger(name)) return .of(.pad, action.kind == .axis and binding.sign < 0);
            return if (action.kind == .digital and isStick(name)) .pad else null;
        },
    };
}

/// What `action` has in `list`.
pub fn inputsOf(action: *const Action, list: List) Inputs {
    var inputs: Inputs = .{};
    for (action.slice()) |*binding| {
        if (listOf(action, binding) == list) inputs.add(binding.*);
    }
    return inputs;
}

/// What a player changed about one action.
pub const Change = struct {
    action: action_map.Text(action_map.max_name_len) = .{},
    /// The lists that are the player's; the others stay the project's.
    written: u4 = 0,
    lists: [4]Inputs = @splat(.{}),
    /// Press once instead of holding: the player's word on this action, or
    /// null to follow `hold.once`.
    once: ?bool = null,

    /// The player's own list, or null where the project's stands.
    pub fn list(self: *const Change, which: List) ?*const Inputs {
        return if (self.written & which.bit() != 0) &self.lists[@backingInt(which)] else null;
    }

    fn setList(self: *Change, which: List, inputs: ?*const Inputs) void {
        if (inputs) |given| {
            self.lists[@backingInt(which)] = given.*;
            self.written |= which.bit();
        } else {
            self.lists[@backingInt(which)] = .{};
            self.written &= ~which.bit();
        }
    }

    fn isNothing(self: *const Change) bool {
        return self.written == 0 and self.once == null;
    }
};

/// One player's row of the file.
pub const Player = struct {
    options: Values = .{},
    /// By action name, sorted, so the file has one form.
    changes: std.ArrayList(Change) = .empty,

    pub fn deinit(self: *Player, allocator: Allocator) void {
        self.changes.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: *const Player, allocator: Allocator) error{OutOfMemory}!Player {
        return .{ .options = self.options, .changes = try self.changes.clone(allocator) };
    }

    /// Whether they play the game as its maker left it.
    pub fn untouched(self: *const Player) bool {
        return self.changes.items.len == 0 and self.options.untouched();
    }

    /// Whether `effective` would make them a map of their own: a larger text
    /// or a softer shake leaves them the project's.
    pub fn changesMap(self: *const Player) bool {
        if (self.changes.items.len != 0) return true;
        for (map_options) |option| if (!self.options.isDefault(option)) return true;
        return false;
    }

    /// Where `name` is in `changes`, or where it would go.
    fn place(self: *const Player, name: []const u8) struct { index: usize, found: bool } {
        var low: usize = 0;
        var high = self.changes.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.ascii.orderIgnoreCase(self.changes.items[middle].action.slice(), name)) {
                .lt => low = middle + 1,
                .gt => high = middle,
                .eq => return .{ .index = middle, .found = true },
            }
        }
        return .{ .index = low, .found = false };
    }

    pub fn changeOf(self: *const Player, name: []const u8) ?*const Change {
        const where = self.place(name);
        return if (where.found) &self.changes.items[where.index] else null;
    }

    fn ensure(self: *Player, allocator: Allocator, name: []const u8) error{OutOfMemory}!?*Change {
        const where = self.place(name);
        if (where.found) return &self.changes.items[where.index];
        if (name.len == 0 or name.len > action_map.max_name_len or self.changes.items.len >= max_changes) return null;
        try self.changes.insert(allocator, where.index, .{});
        const change = &self.changes.items[where.index];
        change.action.set(name);
        return change;
    }

    /// Forget a change that no longer says anything.
    fn tidy(self: *Player, name: []const u8) void {
        const where = self.place(name);
        if (where.found and self.changes.items[where.index].isNothing()) _ = self.changes.orderedRemove(where.index);
    }

    /// **Give `action`, the project's, these inputs in `list`** (none: it has
    /// none there). A list that is the project's own again, as this player has
    /// it, is no change and is forgotten.
    pub fn setInputs(self: *Player, allocator: Allocator, action: *const Action, list: List, inputs: *const Inputs) error{OutOfMemory}!void {
        const change = try self.ensure(allocator, action.getName()) orelse return;
        var theirs = action.*;
        if (self.options.on(.sticks_swapped)) swapSticks(&theirs);
        const own = inputsOf(&theirs, list);
        change.setList(list, if (inputs.eql(&own)) null else inputs);
        self.tidy(action.getName());
    }

    /// Press once instead of holding, for one action (null: as `hold.once`).
    pub fn setOnce(self: *Player, allocator: Allocator, action: []const u8, once: ?bool) error{OutOfMemory}!void {
        const change = try self.ensure(allocator, action) orelse return;
        change.once = once;
        self.tidy(action);
    }

    /// Back to the project's own inputs on one device (null: on both), and
    /// with both its own way of holding.
    pub fn forget(self: *Player, action: []const u8, device: ?Device) void {
        const where = self.place(action);
        if (!where.found) return;
        const change = &self.changes.items[where.index];
        for (std.enums.values(List)) |list| {
            if (device == null or list.side() == device.?) change.setList(list, null);
        }
        if (device == null) change.once = null;
        self.tidy(action);
    }

    /// `forget` for every action.
    pub fn forgetAll(self: *Player, device: ?Device) void {
        var index = self.changes.items.len;
        while (index > 0) {
            index -= 1;
            const name = self.changes.items[index].action;
            self.forget(name.slice(), device);
        }
    }
};

/// The whole file.
pub const Book = struct {
    players: [max_players]Player = @splat(.{}),

    pub fn deinit(self: *Book, allocator: Allocator) void {
        for (&self.players) |*player| player.deinit(allocator);
    }

    pub fn untouched(self: *const Book) bool {
        for (&self.players) |*player| if (!player.untouched()) return false;
        return true;
    }
};

// ─── The map a player plays with ───────────────────────────────────────────

/// Whether an action turns the view: the mouse moves it, or it is called so.
pub fn isLook(action: *const Action) bool {
    if (action.kind != .axis) return false;
    for ([_][]const u8{ "look", "camera" }) |word| if (std.ascii.startsWithIgnoreCase(action.getName(), word)) return true;
    for (action.slice()) |*binding| if (binding.source == .axis and action_map.isMouseMotion(binding.main())) return true;
    return false;
}

/// Whether it does so up and down.
pub fn isVertical(action: *const Action) bool {
    for (action.slice()) |*binding| {
        if (binding.source != .axis) continue;
        const name = binding.main();
        if (std.ascii.eqlIgnoreCase(name, "mousedy") or std.ascii.eqlIgnoreCase(name, "righty") or std.ascii.eqlIgnoreCase(name, "lefty")) return true;
    }
    return false;
}

/// **Actions that are kept down while they last** (sprint, aim, block): what
/// `hold.once` makes one press of. The project's `"held": true` says so, and
/// so do the words every game uses for one.
pub fn isHeld(action: *const Action) bool {
    if (action.kind != .digital or action.trigger != .press) return false;
    if (action.held) |said| return said;
    var words = std.mem.tokenizeAny(u8, action.getName(), "_- .");
    while (words.next()) |word| {
        for ([_][]const u8{ "sprint", "run", "aim", "crouch", "sneak", "walk", "block", "guard", "shield", "zoom", "scope" }) |known| {
            if (std.ascii.eqlIgnoreCase(word, known)) return true;
        }
    }
    return false;
}

/// **Whether `option` changes anything in a game with this map**: how fast
/// looking turns is nothing to a game that never looks, and a player's page
/// leaves it out (`ui/settings_page.zig`). An option that is not about the
/// map is always of use.
pub fn ofUse(map: *const ActionMap, option: player_options.Option) bool {
    if (std.mem.indexOfScalar(player_options.Option, &heard_by_some, option) == null) return true;
    for (map.slice()) |*action| {
        if (action.player and !action_map.isMenuAction(action.getName()) and hears(action, option)) return true;
    }
    return false;
}

/// The options only some actions hear of.
const heard_by_some = [_]player_options.Option{ .look_mouse, .look_stick, .look_invert_y, .look_invert_x, .gyro_aim, .gyro_speed, .sticks_swapped, .sticks_dead_zone, .hold_once, .hold_timing };

fn hears(action: *const Action, option: player_options.Option) bool {
    return switch (option) {
        .look_mouse => isLook(action) and usesMouse(action),
        .look_stick => isLook(action) and usesStick(action),
        .look_invert_y => isLook(action) and isVertical(action),
        .look_invert_x => isLook(action) and !isVertical(action),
        .gyro_aim, .gyro_speed => isLook(action) and (usesMouse(action) or usesStick(action)),
        .sticks_swapped, .sticks_dead_zone => usesStick(action),
        .hold_once => isHeld(action),
        .hold_timing => action.trigger != .press and action.trigger != .toggle,
        else => false,
    };
}

/// The options `effective` reads.
const map_options = [_]player_options.Option{ .look_mouse, .look_stick, .look_invert_y, .look_invert_x, .gyro_aim, .sticks_swapped, .sticks_dead_zone, .hold_once, .hold_timing, .one_hand };

/// **The map `player` plays with**: `base`, the project's own, with their
/// inputs behind the same actions and their options on top. The caller frees it
/// (`deinit`) and keeps `base`.
///
/// Every action keeps its place, its name and its kind: the network's frames
/// and a replay's rows are in the map's order.
pub fn effective(allocator: Allocator, base: *const ActionMap, player: *const Player) error{OutOfMemory}!ActionMap {
    var map = try base.clone(allocator);
    errdefer map.deinit();
    const options = &player.options;
    map.timing = base.timing * options.get(.hold_timing);
    const tilting = options.word(.gyro_aim);
    const tilts = !std.mem.eql(u8, tilting, "off");
    if (std.mem.eql(u8, tilting, "aiming")) map.turning = aimingOf(base);
    for (0..map.count) |index| {
        const action = map.at(index);
        if (action_map.isMenuAction(action.getName())) continue;
        const change = player.changeOf(action.getName());
        // The project's inputs change places, not those the player picked.
        if (options.on(.sticks_swapped)) swapSticks(action);
        if (change) |found| rebind(action, found);
        const zone = options.get(.sticks_dead_zone);
        if (zone > action.dead_zone and usesStick(action)) action.dead_zone = zone;
        if (isLook(action)) {
            action.mouse_scale *= options.get(.look_mouse);
            action.stick_scale *= options.get(.look_stick);
            const inverted = if (isVertical(action)) options.on(.look_invert_y) else options.on(.look_invert_x);
            if (inverted) action.invert = !action.invert;
            if (tilts) addTilt(action, inverted, options.get(.gyro_speed));
        }
        const once = if (change) |found| found.once else null;
        if (action.kind == .digital and action.trigger == .press) action.toggled = once orelse (options.on(.hold_once) and isHeld(action));
    }
    return map;
}

/// What "while aiming" is in a game: its action for it, by the words `isHeld`
/// knows, or the left trigger.
fn aimingOf(map: *const ActionMap) ActionMap.Turning {
    for (map.slice(), 0..) |*action, index| {
        if (action.kind != .digital) continue;
        var words = std.mem.tokenizeAny(u8, action.getName(), "_- .");
        while (words.next()) |word| for ([_][]const u8{ "aim", "scope", "zoom" }) |known| {
            if (std.ascii.eqlIgnoreCase(word, known)) return .{ .action = index };
        };
    }
    return .left_trigger;
}

/// Turning the controller moves the view the way the mouse does, or the stick
/// where there is no mouse, and a view that is reversed is not: hands that
/// tilt up look up.
fn addTilt(action: *Action, inverted: bool, scale: f32) void {
    var like: ?*const Binding = null;
    for (action.slice()) |*binding| {
        if (binding.source != .axis or binding.isChord()) continue;
        const mouse = action_map.isMouseMotion(binding.main());
        if (!mouse and (like != null or !isStick(binding.main()))) continue;
        like = binding;
        if (mouse) break;
    }
    const model = like orelse return;
    const sign = if (inverted) -model.sign else model.sign;
    action.gyro_scale = scale;
    _ = action.bind(.axis, if (isVertical(action)) gyro.y_axis else gyro.x_axis, sign);
}

/// `change`'s lists in place of the action's own.
fn rebind(action: *Action, change: *const Change) void {
    if (change.written == 0) return;
    var kept: Action = action.*;
    kept.binding_count = 0;
    for (action.slice()) |*binding| {
        const list = listOf(action, binding);
        if (list != null and change.list(list.?) != null) continue;
        kept.bindings[kept.binding_count] = binding.*;
        kept.binding_count += 1;
    }
    for (std.enums.values(List)) |list| {
        const inputs = change.list(list) orelse continue;
        for (inputs.slice()) |*binding| {
            if (kept.binding_count == kept.bindings.len) break;
            var given = binding.*;
            // A stick's direction is a digital action's own; everything else
            // pushes the end its list is for.
            if (!(given.source == .axis and isStick(given.main()))) given.sign = if (list.isNegative()) -1 else 1;
            if (!allowed(action, &given)) continue;
            kept.bindings[kept.binding_count] = given;
            kept.binding_count += 1;
        }
    }
    action.* = kept;
}

/// Whether `action` can take the input at all: half a stick is no end of an
/// axis.
pub fn allowed(action: *const Action, binding: *const Binding) bool {
    if (binding.source != .axis) return true;
    const name = binding.main();
    return isTrigger(name) or (action.kind == .digital and isStick(name));
}

fn usesMouse(action: *const Action) bool {
    for (action.slice()) |*binding| if (binding.source == .axis and action_map.isMouseMotion(binding.main())) return true;
    return false;
}

fn usesStick(action: *const Action) bool {
    for (action.slice()) |*binding| if (binding.source == .axis and isStick(binding.main())) return true;
    return false;
}

/// The left stick's bindings on the right one and the other way round, and
/// their buttons with them.
fn swapSticks(action: *Action) void {
    const pairs = [_][2][]const u8{ .{ "leftx", "rightx" }, .{ "lefty", "righty" }, .{ "leftstick", "rightstick" } };
    for (action.bindings[0..action.binding_count]) |*binding| {
        if (binding.isChord() or (binding.source != .axis and binding.source != .button)) continue;
        for (pairs) |pair| {
            const other = if (std.ascii.eqlIgnoreCase(binding.getName(), pair[0])) pair[1] else if (std.ascii.eqlIgnoreCase(binding.getName(), pair[1])) pair[0] else continue;
            binding.* = Binding.init(binding.source, other, binding.sign) orelse continue;
            break;
        }
    }
}

// ─── The file ──────────────────────────────────────────────────────────────

pub const ParseError = error{ Malformed, OutOfMemory };

/// Read the file. What cannot be a setting is left out and the rest kept: a
/// player must not lose their controls to one bad line.
pub fn parse(allocator: Allocator, text: []const u8) ParseError!Book {
    var parsed = try treeOf(allocator, text);
    defer parsed.deinit();
    const root = parsed.value.object;
    var book: Book = .{};
    errdefer book.deinit(allocator);
    const list = switch (root.get("players") orelse return book) {
        .array => |array| array.items,
        else => return error.Malformed,
    };
    for (list[0..@min(list.len, max_players)], book.players[0..@min(list.len, max_players)]) |item, *player| {
        const row = objectOf(item) orelse continue;
        if (objectOf(row.get("options"))) |options| {
            for (&player_options.table) |*info| {
                const value = options.get(info.name) orelse continue;
                if (player_options.readValue(info.option, value)) |read| player.options.set(info.option, read);
            }
        }
        const controls = objectOf(row.get("controls")) orelse continue;
        var rows = controls.iterator();
        while (rows.next()) |entry| try readChange(allocator, player, entry.key_ptr.*, entry.value_ptr.*);
    }
    return book;
}

/// The file as JSON, when it is one of ours: an object with the version in it.
fn treeOf(allocator: Allocator, text: []const u8) ParseError!std.json.Parsed(std.json.Value) {
    // What stays in it is written out again, and the writer has room for so
    // many levels and no more.
    if (json_depth.exceeds(text, json_depth.max_depth)) return error.Malformed;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{ .duplicate_field_behavior = .use_last }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    errdefer parsed.deinit();
    const root = objectOf(parsed.value) orelse return error.Malformed;
    if (root.get(version_key) == null) return error.Malformed;
    return parsed;
}

fn objectOf(value: ?std.json.Value) ?Object {
    return switch (value orelse return null) {
        .object => |object| object,
        else => null,
    };
}

/// What stands under `key`, null for nothing.
fn standing(old: ?Object, key: []const u8) ?std.json.Value {
    return (old orelse return null).get(key);
}

/// One list of inputs, as far as this version knows them. Null when it knows
/// none of what is there, which is then no list of no inputs.
fn readList(list: List, value: std.json.Value) ?Inputs {
    const items = switch (value) {
        .array => |array| array.items,
        else => return null,
    };
    var inputs: Inputs = .{};
    for (items) |item| switch (item) {
        .string => |text| if (readInput(list.side(), text)) |binding| inputs.add(binding),
        else => {},
    };
    return if (inputs.count == 0 and items.len != 0) null else inputs;
}

fn readChange(allocator: Allocator, player: *Player, name: []const u8, value: std.json.Value) error{OutOfMemory}!void {
    const row = objectOf(value) orelse return;
    const change = try player.ensure(allocator, name) orelse return;
    for (std.enums.values(List)) |list| {
        const inputs = readList(list, row.get(@tagName(list)) orelse continue) orelse continue;
        change.setList(list, &inputs);
    }
    if (row.get("once")) |once| switch (once) {
        .bool => |flag| change.once = flag,
        else => {},
    };
    player.tidy(name);
}

/// **An input as the file and the commands spell it**: a key or `Mouse1` on the
/// keyboard's side, a button, a trigger or `-lefty` on a controller's. Null for
/// what is none.
pub fn readInput(device: Device, text: []const u8) ?Binding {
    const said = std.mem.trim(u8, text, " \t");
    if (said.len == 0) return null;
    switch (device) {
        .keyboard => {
            const last = if (std.mem.lastIndexOfScalar(u8, said, '+')) |plus| std.mem.trim(u8, said[plus + 1 ..], " ") else said;
            const source: action_map.Source = if (std.ascii.startsWithIgnoreCase(last, "Mouse") and last.len == 6 and std.ascii.isDigit(last[5])) .mouse else .key;
            return Binding.init(source, said, 1);
        },
        .pad => {
            const direction: i8 = if (said[0] == '-') -1 else 1;
            const bare = if (said[0] == '-' or said[0] == '+') said[1..] else said;
            const binding: Binding = Binding.init(.button, bare, 1) orelse return null;
            const name = binding.main();
            if (isStick(name) or isTrigger(name)) return Binding.init(.axis, bare, direction);
            return if (action_map.isKnownButton(name)) binding else null;
        },
    }
}

/// Room for any input as `inputText` spells it.
pub const max_input_text: usize = action_map.max_binding_len + 1;

/// The other way: `J`, `Mouse1`, `west`, `righttrigger`, `-lefty`.
pub fn inputText(binding: *const Binding, buffer: []u8) []const u8 {
    if (binding.source != .axis or binding.sign > 0 or isTrigger(binding.main())) return binding.getName();
    return std.fmt.bufPrint(buffer, "-{s}", .{binding.getName()}) catch binding.getName();
}

/// The file's text (caller frees), one form for one set of settings.
pub fn write(allocator: Allocator, book: *const Book) error{OutOfMemory}![]u8 {
    return writeOver(allocator, book, "");
}

/// **The same over `old`, the file as it is now** ("" for none). What this
/// version does not know in there stays as it stands: a later one's options, a
/// button only that one has, a ninth player, its number. What this version
/// knows is `book`'s, spelled as it was where it says the same.
pub fn writeOver(allocator: Allocator, book: *const Book, old: []const u8) error{OutOfMemory}![]u8 {
    var parsed: ?std.json.Parsed(std.json.Value) = treeOf(allocator, old) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => null,
    };
    defer if (parsed) |*tree| tree.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeBook(&jws, book, if (parsed) |tree| tree.value.object else null) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The same on one line, for a recording's header; empty when nobody has
/// changed anything. Caller frees.
pub fn writeLine(allocator: Allocator, book: *const Book) error{OutOfMemory}![]u8 {
    for (&book.players) |*player| {
        if (!player.untouched()) break;
    } else return &.{};
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writeBook(&jws, book, null) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const WriteError = std.json.Stringify.Error;

fn writeBook(jws: *std.json.Stringify, book: *const Book, old: ?Object) WriteError!void {
    const rows: []const std.json.Value = switch (standing(old, "players") orelse .null) {
        .array => |array| array.items,
        else => &.{},
    };
    var used: usize = if (rows.len > max_players) max_players else 0;
    for (&book.players, 0..) |*player, index| {
        if (hasPlayer(player, if (index < rows.len) objectOf(rows[index]) else null)) used = @max(used, index + 1);
    }
    try jws.beginObject();
    try jws.objectField(version_key);
    try jws.write(switch (standing(old, version_key) orelse .null) {
        .integer => |theirs| @max(theirs, version),
        else => version,
    });
    try jws.objectField("players");
    try jws.beginArray();
    for (book.players[0..used], 0..) |*player, index| try writePlayer(jws, player, if (index < rows.len) objectOf(rows[index]) else null);
    if (rows.len > max_players) for (rows[max_players..]) |row| try jws.write(row);
    try jws.endArray();
    try writeOthers(jws, old, &.{ version_key, "players" });
    try jws.endObject();
}

/// What stands under one key of the file from now on.
const Field = union(enum) {
    nothing,
    /// The book's.
    ours,
    /// What stood there.
    as_it_was: std.json.Value,

    /// `same`: what stands there reads as what the book has.
    fn pick(there: ?std.json.Value, same: bool, any: bool) Field {
        if (there) |value| if (same) return .{ .as_it_was = value };
        return if (any) .ours else .nothing;
    }

    /// The key, and what stood there; true when the book's is to follow.
    fn begin(self: Field, jws: *std.json.Stringify, key: []const u8) WriteError!bool {
        if (self == .nothing) return false;
        try jws.objectField(key);
        if (self == .ours) return true;
        try jws.write(self.as_it_was);
        return false;
    }
};

fn optionField(player: *const Player, info: *const player_options.Info, old: ?Object) Field {
    const there = standing(old, info.name);
    const read = if (there) |value| player_options.readValue(info.option, value) orelse info.default else info.default;
    return .pick(there, read == player.options.get(info.option), !player.options.isDefault(info.option));
}

fn listField(change: *const Change, list: List, old: ?Object) Field {
    const there = standing(old, @tagName(list));
    const read: ?Inputs = if (there) |value| readList(list, value) else null;
    const here = change.list(list);
    const same = if (here) |inputs| read != null and inputs.eql(&read.?) else read == null;
    return .pick(there, same, here != null);
}

fn onceField(change: *const Change, old: ?Object) Field {
    const there = standing(old, "once");
    const read: ?bool = switch (there orelse .null) {
        .bool => |flag| flag,
        else => null,
    };
    return .pick(there, std.meta.eql(read, change.once), change.once != null);
}

/// The keys this version knows of one control's row, and of one player's.
const change_keys = [_][]const u8{ "keyboard", "negative_keyboard", "pad", "negative_pad", "once" };
const player_keys = [_][]const u8{ "controls", "options" };

fn isKnown(known: []const []const u8, key: []const u8) bool {
    for (known) |name| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

fn hasOthers(old: ?Object, known: []const []const u8) bool {
    for ((old orelse return false).keys()) |key| if (!isKnown(known, key)) return true;
    return false;
}

/// Everything of `old` under keys this version does not know.
fn writeOthers(jws: *std.json.Stringify, old: ?Object, known: []const []const u8) WriteError!void {
    const there = old orelse return;
    for (there.keys(), there.values()) |key, value| {
        if (isKnown(known, key)) continue;
        try jws.objectField(key);
        try jws.write(value);
    }
}

fn hasChange(change: *const Change, old: ?Object) bool {
    for (std.enums.values(List)) |list| if (listField(change, list, old) != .nothing) return true;
    return onceField(change, old) != .nothing or hasOthers(old, &change_keys);
}

fn writeChange(jws: *std.json.Stringify, change: *const Change, old: ?Object) WriteError!void {
    try jws.beginObject();
    for (std.enums.values(List)) |list| {
        if (try listField(change, list, old).begin(jws, @tagName(list))) try writeInputs(jws, change.list(list).?);
    }
    if (try onceField(change, old).begin(jws, "once")) try jws.write(change.once.?);
    try writeOthers(jws, old, &change_keys);
    try jws.endObject();
}

/// A control of the file nobody changed here: what this version cannot read
/// of it stays.
fn isLeft(player: *const Player, name: []const u8, value: std.json.Value) bool {
    if (player.changeOf(name) != null) return false;
    return if (objectOf(value)) |row| hasChange(&.{}, row) else true;
}

fn hasControls(player: *const Player, old: ?Object) bool {
    if (player.changes.items.len != 0) return true;
    const there = old orelse return false;
    for (there.keys(), there.values()) |name, value| if (isLeft(player, name, value)) return true;
    return false;
}

fn isOption(key: []const u8) bool {
    for (&player_options.table) |*info| if (std.mem.eql(u8, info.name, key)) return true;
    return false;
}

fn hasOptions(player: *const Player, old: ?Object) bool {
    for (&player_options.table) |*info| if (optionField(player, info, old) != .nothing) return true;
    for ((old orelse return false).keys()) |key| if (!isOption(key)) return true;
    return false;
}

fn hasPlayer(player: *const Player, old: ?Object) bool {
    return hasControls(player, objectOf(standing(old, "controls"))) or
        hasOptions(player, objectOf(standing(old, "options"))) or hasOthers(old, &player_keys);
}

fn writePlayer(jws: *std.json.Stringify, player: *const Player, old: ?Object) WriteError!void {
    try jws.beginObject();
    const controls = objectOf(standing(old, "controls"));
    if (hasControls(player, controls)) {
        try jws.objectField("controls");
        try jws.beginObject();
        for (player.changes.items) |*change| {
            try jws.objectField(change.action.slice());
            try writeChange(jws, change, rowNamed(controls, change.action.slice()));
        }
        if (controls) |there| for (there.keys(), there.values()) |name, value| {
            if (!isLeft(player, name, value)) continue;
            try jws.objectField(name);
            if (objectOf(value)) |row| try writeChange(jws, &.{}, row) else try jws.write(value);
        };
        try jws.endObject();
    }
    const options = objectOf(standing(old, "options"));
    if (hasOptions(player, options)) {
        try jws.objectField("options");
        try jws.beginObject();
        for (&player_options.table) |*info| {
            if (try optionField(player, info, options).begin(jws, info.name)) try player_options.writeValue(jws, info.option, player.options.get(info.option));
        }
        if (options) |there| for (there.keys(), there.values()) |name, value| {
            if (isOption(name)) continue;
            try jws.objectField(name);
            try jws.write(value);
        };
        try jws.endObject();
    }
    try writeOthers(jws, old, &player_keys);
    try jws.endObject();
}

/// The file's row of a control, whatever its letters' case.
fn rowNamed(controls: ?Object, name: []const u8) ?Object {
    const there = controls orelse return null;
    if (there.get(name)) |value| return objectOf(value);
    for (there.keys(), there.values()) |key, value| if (std.ascii.eqlIgnoreCase(key, name)) return objectOf(value);
    return null;
}

/// Inputs as a list of words.
fn writeInputs(jws: *std.json.Stringify, inputs: *const Inputs) WriteError!void {
    try jws.beginArray();
    for (inputs.slice()) |*binding| {
        var buffer: [action_map.max_binding_len + 1]u8 = undefined;
        try jws.write(inputText(binding, &buffer));
    }
    try jws.endArray();
}

test {
    _ = @import("player_settings_tests.zig");
}
