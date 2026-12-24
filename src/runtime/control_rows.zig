//! **The rows of a controls page** (docs/CONTROLS.md → "The controls page"):
//! what a player sees of the input map, two inputs a device beside each name,
//! what clashes when they change one, and the ways out of it.
//!
//! A row is what a person thinks of as one thing to do. A game often reads it
//! twice: `Horizontal` pushed left and the action `left` are both "Left", on
//! the same keys in `project.json`. Those are one row, and changing it changes
//! both. The menus' own actions and `pause` are never rows: with them changed
//! there might be no way back to this page.
//!
//! Pure: the project's map and one player's settings, in; rows, clashes and
//! new settings, out. The page that shows it is `ui/settings_page.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const action_map = @import("action_map.zig");
const action_context = @import("action_context.zig");
const player_options = @import("player_options.zig");
const player_settings = @import("player_settings.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const Device = player_settings.Device;
const Inputs = player_settings.Inputs;
const List = player_settings.List;
const Player = player_settings.Player;

/// The inputs a page shows for one device.
pub const slots: usize = 2;

/// One end of one action: a digital action has one, an axis two.
pub const End = struct {
    action: u16,
    negative: bool = false,
};

/// The most ends one row changes together.
pub const max_ends: usize = 6;

pub const Row = struct {
    ends: [max_ends]End = @splat(.{ .action = 0 }),
    count: u8 = 0,

    pub fn slice(self: *const Row) []const End {
        return self.ends[0..self.count];
    }

    /// The end the row is named after: an action of its own before one end of
    /// an axis, and what the player has before what comes along with it.
    fn lead(self: *const Row, map: *const ActionMap) End {
        for ([_]bool{ true, false }) |players| {
            for (self.slice()) |end| {
                const action = &map.slice()[end.action];
                if (action.kind == .digital and action.player == players) return end;
            }
            for (self.slice()) |end| if (map.slice()[end.action].player == players) return end;
        }
        return self.ends[0];
    }

    /// Whether any of it is a control of the player's.
    fn isPlayers(self: *const Row, map: *const ActionMap) bool {
        for (self.slice()) |end| if (map.slice()[end.action].player) return true;
        return false;
    }
};

/// One row in words, as every door says it.
pub const View = struct {
    name: []const u8,
    /// The actions it stands for, `-Horizontal` an axis' other end.
    actions: []const []const u8 = &.{},
    keyboard: []const []const u8 = &.{},
    pad: []const []const u8 = &.{},
    /// What a player with one hand presses for it (the option `one_hand`): the
    /// key on their side, then each button, `leftstick then dpup` where a tap
    /// of the stick comes first. Empty with both hands.
    one_hand: []const []const u8 = &.{},
    /// Whether any of it is the player's own.
    changed: bool = false,
    /// Pressed once instead of held.
    once: bool = false,
    /// Who else has one of the inputs, in words; empty for nobody.
    clash: []const u8 = "",
};

/// One change to a player's controls in words, as a script asks for it.
pub const Asked = struct {
    player: u8 = 1,
    /// What the page calls it ("Jump") or an action in it (`jump`).
    control: []const u8 = "",
    /// The input it gets; empty clears `slot` on `device`.
    input: ?[]const u8 = null,
    device: ?Device = null,
    /// 1 is what prompts show, 2 the other one.
    slot: u8 = 1,
    /// Another control has the input: null refuses and says whose it is.
    way: ?Way = null,
    once: ?bool = null,
    /// Back to the project's own, `control` alone or every one.
    reset: bool = false,

    /// Whether it changes anything, or only looks.
    pub fn changes(self: *const Asked) bool {
        return self.input != null or self.once != null or self.reset;
    }
};

/// **The rows of the project's `map`** (caller frees), in its order: what a
/// player of this game has (`Action.player`). An action that is not theirs but
/// another name for one that is, `left` beside `Horizontal`, stays in its row,
/// so both follow a change.
pub fn build(allocator: Allocator, map: *const ActionMap) error{OutOfMemory}![]Row {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(allocator);
    for (map.slice(), 0..) |*action, index| {
        if (action_map.isMenuAction(action.getName()) or index > std.math.maxInt(u16)) continue;
        // A series of other actions has no button of its own.
        if (action.trigger == .combo) continue;
        // Left before Right, and Up before Down.
        const upright = action.kind == .axis and isUpright(action);
        const both = [_]End{ .{ .action = @intCast(index), .negative = !upright }, .{ .action = @intCast(index), .negative = upright } };
        const ends: []const End = if (action.kind == .axis) &both else &.{.{ .action = @intCast(index) }};
        for (ends) |end| {
            const keys = player_settings.inputsOf(action, .of(.keyboard, end.negative));
            const buttons = player_settings.inputsOf(action, .of(.pad, end.negative));
            // Looking around has no button: its speed is among the options.
            if (action.kind == .axis and keys.count == 0 and buttons.count == 0) continue;
            const home: ?*Row = for (rows.items) |*row| {
                if (row.count < max_ends and joins(map, row, end, &keys, &buttons)) break row;
            } else null;
            if (home) |row| {
                row.ends[row.count] = end;
                row.count += 1;
            } else {
                var row: Row = .{ .count = 1 };
                row.ends[0] = end;
                try rows.append(allocator, row);
            }
        }
    }
    var kept: usize = 0;
    for (rows.items) |row| {
        if (!row.isPlayers(map)) continue;
        rows.items[kept] = row;
        kept += 1;
    }
    rows.shrinkRetainingCapacity(kept);
    return rows.toOwnedSlice(allocator);
}

/// Whether an axis action's positive end is up or forward, so that a person
/// reads it first: by its name, or by the stick that is behind it.
fn isUpright(action: *const Action) bool {
    for ([_][]const u8{ "Vertical", "MoveY", "Throttle", "LookY" }) |name| {
        if (std.ascii.eqlIgnoreCase(action.getName(), name)) return true;
    }
    for (action.slice()) |*binding| {
        if (binding.source != .axis) continue;
        for ([_][]const u8{ "lefty", "righty", "mousedy" }) |axis| {
            if (std.ascii.eqlIgnoreCase(binding.main(), axis)) return true;
        }
    }
    return false;
}

/// Whether `end` is another name for what `row` already is: the same keys, the
/// same buttons where both have some, in the same contexts, and one of the two
/// an axis. (Two actions of their own on one button are two things to do.)
fn joins(map: *const ActionMap, row: *const Row, end: End, keys: *const Inputs, buttons: *const Inputs) bool {
    const action = &map.slice()[end.action];
    for (row.slice()) |other| {
        const known = &map.slice()[other.action];
        if (known.contexts != action.contexts) return false;
        if (known.kind == .digital and action.kind == .digital) return false;
        if (known.trigger != action.trigger) return false;
        const their_keys = player_settings.inputsOf(known, .of(.keyboard, other.negative));
        const their_buttons = player_settings.inputsOf(known, .of(.pad, other.negative));
        const same_keys = keys.sameSet(&their_keys);
        const same_buttons = buttons.sameSet(&their_buttons);
        if (!same_keys and keys.count != 0 and their_keys.count != 0) return false;
        if (!same_buttons and buttons.count != 0 and their_buttons.count != 0) return false;
        if (!(same_keys and keys.count != 0) and !(same_buttons and buttons.count != 0)) return false;
    }
    return true;
}

/// **What a row has on `device`** in `map` (the project's, or the player's own
/// `effective` one): the first is what a prompt shows.
pub fn inputs(map: *const ActionMap, row: *const Row, device: Device) Inputs {
    var found: Inputs = .{};
    for (row.slice()) |end| {
        const own = player_settings.inputsOf(&map.slice()[end.action], .of(device, end.negative));
        for (own.slice()) |binding| found.add(plain(binding));
    }
    return found;
}

/// A binding as the press it is, whichever end of an axis it pushes.
fn plain(binding: Binding) Binding {
    var bare = binding;
    if (bare.source != .axis or player_settings.isTrigger(bare.main())) bare.sign = 1;
    return bare;
}

/// Whether any of the row's lists is the player's own.
pub fn isChanged(map: *const ActionMap, player: *const Player, row: *const Row, device: ?Device) bool {
    for (row.slice()) |end| {
        const change = player.changeOf(map.slice()[end.action].getName()) orelse continue;
        for (std.enums.values(List)) |list| {
            if (list.isNegative() != end.negative or (device != null and list.side() != device.?)) continue;
            if (change.list(list) != null) return true;
        }
    }
    return false;
}

// ─── Clashes ───────────────────────────────────────────────────────────────

/// Another row that already has the input, and what a player can do about it.
pub const Clash = struct {
    /// The row that has it; null when it is no row's to give: the menu's
    /// button, or the stick that walks.
    row: ?u16 = null,
    /// The action that has it when no row does.
    action: u16 = 0,

    /// Whether the two could trade.
    pub fn canSwap(self: Clash) bool {
        return self.row != null;
    }
};

/// **Who else has `binding`** while `row` could be used: the first of the other
/// rows, or an action no row stands for. Null when it is free.
///
/// Not a clash: the stick behind the row's own axis, two actions of contexts
/// that are never both what the player is doing, two the project itself put on
/// one button, a tap and a hold of the same button, and a chord beside its last
/// key alone.
pub fn clashOf(base: *const ActionMap, theirs: *const ActionMap, rows: []const Row, row: usize, device: Device, binding: *const Binding) ?Clash {
    const wanted = plain(binding.*);
    for (rows, 0..) |*other, index| {
        if (index == row) continue;
        if (!inputs(theirs, other, device).has(&wanted)) continue;
        if (apart(base, &rows[row], other, device)) continue;
        return .{ .row = @intCast(index) };
    }
    for (theirs.slice(), 0..) |*action, index| {
        const name = action.getName();
        if (std.mem.startsWith(u8, name, action_map.defaults.ui_prefix)) continue;
        const menu = action_map.isMenuAction(name);
        if (for (rows[row].slice()) |end| {
            if (end.action == index) break true;
        } else false) continue;
        for (action.slice()) |*own| {
            const taken = if (menu) player_settings.sameInput(&plain(own.*), &wanted) else walks(action, own, &wanted);
            if (!taken) continue;
            if (!menu and !together(base, action.contexts, contextsOf(base, &rows[row]))) continue;
            // The project's own design: the stick pushed up jumps.
            if (inputs(base, &rows[row], device).has(&wanted)) continue;
            return .{ .action = @intCast(index) };
        }
    }
    return null;
}

/// Whether `own`, a stick behind an axis action, is the one `wanted` is half of.
fn walks(action: *const Action, own: *const Binding, wanted: *const Binding) bool {
    if (action.kind != .axis or own.source != .axis or wanted.source != .axis) return false;
    if (player_settings.isTrigger(own.main())) return false;
    return std.ascii.eqlIgnoreCase(own.main(), wanted.main());
}

fn contextsOf(map: *const ActionMap, row: *const Row) action_context.Set {
    return map.slice()[row.ends[0].action].contexts;
}

/// Whether two sets of contexts can be what a player is doing at once. A menu's
/// take the input whole, so they never meet the game's.
fn together(map: *const ActionMap, one: action_context.Set, other: action_context.Set) bool {
    if (map.contexts.isForMenus(one) != map.contexts.isForMenus(other)) return false;
    return one == 0 or other == 0 or one & other != 0;
}

/// Whether two rows on one button are no trouble.
fn apart(base: *const ActionMap, one: *const Row, other: *const Row, device: Device) bool {
    if (!together(base, contextsOf(base, one), contextsOf(base, other))) return true;
    const mine = base.slice()[one.lead(base).action].trigger;
    const theirs = base.slice()[other.lead(base).action].trigger;
    if ((mine == .tap and theirs == .hold) or (mine == .hold and theirs == .tap)) return true;
    // The project's own design: `up` jumps too.
    const own = inputs(base, one, device);
    const others = inputs(base, other, device);
    for (own.slice()) |*binding| if (others.has(binding)) return true;
    return false;
}

/// One row with an input somebody else has as well, in a player's map.
pub const Found = struct {
    row: u16,
    device: Device,
    /// Which of the row's inputs.
    slot: u8,
    clash: Clash,
};

/// **Every clash of `theirs`**, each pair told once for the later row, into
/// `out`; how many there are.
pub fn clashes(base: *const ActionMap, theirs: *const ActionMap, rows: []const Row, out: []Found) usize {
    var count: usize = 0;
    for (rows, 0..) |*row, index| {
        for ([_]Device{ .keyboard, .pad }) |device| {
            const own = inputs(theirs, row, device);
            for (own.slice(), 0..) |*binding, slot| {
                const clash = clashOf(base, theirs, rows, index, device, binding) orelse continue;
                // Told by the one that came later in the list.
                if (clash.row != null and clash.row.? > index) continue;
                if (count < out.len) out[count] = .{ .row = @intCast(index), .device = device, .slot = @intCast(slot), .clash = clash };
                count += 1;
            }
        }
    }
    return count;
}

// ─── Changing a row ────────────────────────────────────────────────────────

/// What to do when somebody has the input.
pub const Way = enum {
    /// The other row gets what this one had there.
    swap,
    /// The other row goes without.
    take,
    /// One press does both.
    both,
};

/// Why an input cannot be had at all.
pub const Refusal = enum {
    /// The system's own key: it never reaches a game whole.
    system,
    /// It opens the menu, and must go on doing so.
    menu,
    /// Half a stick for one end of an axis: only a button, a key or a trigger
    /// pushes one end alone.
    stick,
};

/// Whether `binding` can be given to `row` at all.
pub fn refusal(base: *const ActionMap, row: *const Row, binding: *const Binding) ?Refusal {
    if (isSystem(binding.main())) return .system;
    for (row.slice()) |end| if (!player_settings.allowed(&base.slice()[end.action], binding)) return .stick;
    const wanted = plain(binding.*);
    for (base.slice()) |*action| {
        const name = action.getName();
        if (!action_map.isMenuAction(name) or std.mem.startsWith(u8, name, action_map.defaults.ui_prefix)) continue;
        for (action.slice()) |*own| if (player_settings.sameInput(&plain(own.*), &wanted)) return .menu;
    }
    return null;
}

/// Keys the system keeps for itself.
fn isSystem(name: []const u8) bool {
    for ([_][]const u8{ "Left GUI", "Right GUI", "Application", "PrintScreen", "Power", "Sleep", "guide" }) |known| {
        if (std.ascii.eqlIgnoreCase(name, known)) return true;
    }
    return false;
}

/// **Put `binding` in a row's `slot` on `device`** (null: clear it). The second
/// slot stands for every input past the first. `way` says what becomes of the
/// rows that had it (`clashOf`); without a clash it does nothing.
pub fn assign(allocator: Allocator, base: *const ActionMap, player: *Player, rows: []const Row, row: usize, device: Device, slot: usize, binding: ?Binding, way: Way) error{OutOfMemory}!void {
    var theirs = try player_settings.effective(allocator, base, player);
    defer theirs.deinit();
    const had = inputs(&theirs, &rows[row], device);
    const wanted: ?Binding = if (binding) |given| plain(given) else null;
    if (wanted) |given| if (way != .both) {
        // What this row had there goes to the first that loses it.
        var trade: ?Binding = if (way == .swap and slot < had.count and !player_settings.sameInput(&had.items[slot], &given)) had.items[slot] else null;
        for (rows, 0..) |*other, index| {
            var others = inputs(&theirs, other, device);
            if (index == row or !others.has(&given) or apart(base, &rows[row], other, device)) continue;
            if (trade != null and !others.has(&trade.?)) {
                // In its place, so the other row's first input stays its first.
                for (others.items[0..others.count]) |*item| if (player_settings.sameInput(item, &given)) {
                    item.* = trade.?;
                };
                trade = null;
            } else others.drop(&given);
            try setRow(allocator, base, player, other, device, &others);
        }
    };
    var next: Inputs = .{};
    if (slot == 0) {
        if (wanted) |given| next.add(given);
        for (had.slice(), 0..) |item, place| if (place != 0) next.add(item);
    } else {
        // An input it had in the first slot moves here.
        if (had.count > 0 and !(wanted != null and player_settings.sameInput(&had.items[0], &wanted.?))) next.add(had.items[0]);
        if (wanted) |given| next.add(given);
    }
    try setRow(allocator, base, player, &rows[row], device, &next);
}

/// `list` for every end of `row` that has the device in the project's map, or
/// for all of them when none has.
fn setRow(allocator: Allocator, base: *const ActionMap, player: *Player, row: *const Row, device: Device, list: *const Inputs) error{OutOfMemory}!void {
    var any = false;
    for (row.slice()) |end| any = any or player_settings.inputsOf(&base.slice()[end.action], .of(device, end.negative)).count != 0;
    for (row.slice()) |end| {
        const action = &base.slice()[end.action];
        const which: List = .of(device, end.negative);
        if (any and player_settings.inputsOf(action, which).count == 0) continue;
        try player.setInputs(allocator, action, which, list);
    }
}

/// The project's own inputs again for one row.
pub fn reset(base: *const ActionMap, player: *Player, row: *const Row, device: ?Device) void {
    for (row.slice()) |end| player.forget(base.slice()[end.action].getName(), device);
}

// ─── Words ─────────────────────────────────────────────────────────────────

/// **What a page calls the row**: the game's own line `controls.<action>` in
/// this language, else the action's `label` (both say an axis's two ends,
/// `Left / Right`), else its name in words. `buffer` holds what is made here.
pub fn labelOf(map: *const ActionMap, row: *const Row, words: player_options.Words, buffer: []u8) []const u8 {
    // What the author wrote wins, whichever of the row's ends has it.
    for (row.slice()) |end| {
        const action = &map.slice()[end.action];
        const line = words.sayOf("controls.", action.getName(), "", "");
        const said = if (line.len != 0) line else sayLabel(action.label.slice(), words);
        if (said.len == 0) continue;
        if (action.kind == .digital) return said;
        if (half(said, end.negative)) |part| return part;
    }
    const end = row.lead(map);
    const action = &map.slice()[end.action];
    if (action.kind == .digital) return nameWords(map, action.getName(), words, buffer);
    for (known_ends) |known| {
        if (std.ascii.eqlIgnoreCase(action.getName(), known[0])) return sayPlain(known[if (end.negative) 1 else 2], words);
    }
    var name: [64]u8 = undefined;
    const spoken = nameWords(map, action.getName(), words, &name);
    return std.fmt.bufPrint(buffer, "{s} {s}", .{ spoken, if (end.negative) "−" else "+" }) catch action.getName();
}

/// The axes every game calls the same, and their two ends.
const known_ends = [_][3][]const u8{
    .{ "Horizontal", "Left", "Right" },
    .{ "Vertical", "Back", "Forward" },
    .{ "MoveX", "Left", "Right" },
    .{ "MoveY", "Back", "Forward" },
    .{ "Throttle", "Brake", "Accelerate" },
    .{ "Steer", "Steer left", "Steer right" },
    .{ "LookX", "Look left", "Look right" },
    .{ "LookY", "Look down", "Look up" },
};

/// The game's own word for one of ours, by the key `controls.steer_left`.
fn sayPlain(english: []const u8, words: player_options.Words) []const u8 {
    var key: [32]u8 = undefined;
    for (english, key[0..english.len]) |byte, *slot| slot.* = if (byte == ' ') '_' else std.ascii.toLower(byte);
    return words.sayOf("controls.", key[0..english.len], "", english);
}

fn sayLabel(label: []const u8, words: player_options.Words) []const u8 {
    if (label.len > 1 and label[0] == '@') return words.say(label[1..], label);
    return label;
}

/// One end's half of `Left / Right`: the negative end's first.
fn half(label: []const u8, negative: bool) ?[]const u8 {
    const slash = std.mem.indexOf(u8, label, " / ") orelse return null;
    return if (negative) std.mem.trim(u8, label[0..slash], " ") else std.mem.trim(u8, label[slash + 3 ..], " ");
}

/// `use_item` as "Use item", `fireBig` as "Fire big"; a keyboard hand's action
/// as "Light (Left hand)", and `p2_jump` of a second person at the same keys as
/// "Jump (Player 2)".
fn nameWords(map: *const ActionMap, name: []const u8, words: player_options.Words, buffer: []u8) []const u8 {
    const hand = map.handOf(name);
    const seat = if (hand == null) action_map.seatInName(name) else null;
    const bare = if (hand) |index| name[map.handPrefix(index).len..] else if (seat != null) name[3..] else name;
    var writer: std.Io.Writer = .fixed(buffer);
    var last: u8 = ' ';
    for (bare) |byte| {
        const space = byte == '_' or byte == '-' or byte == '.' or byte == ' ';
        const hump = std.ascii.isUpper(byte) and std.ascii.isLower(last);
        if (hump) writer.writeByte(' ') catch return name;
        const first = writer.end == 0;
        writer.writeByte(if (space) ' ' else if (first) std.ascii.toUpper(byte) else if (hump) std.ascii.toLower(byte) else byte) catch return name;
        last = byte;
    }
    if (hand) |index| writer.print(" ({s})", .{map.handName(index)}) catch return name;
    if (seat) |player| writer.print(" ({s} {d})", .{ words.say("settings.player", "Player"), player }) catch return name;
    return writer.buffered();
}

test {
    _ = @import("control_rows_tests.zig");
}
