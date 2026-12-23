//! **`{action:jump}` in a line of text** (docs/CONTROLS.md → "Button
//! prompts"): which action a binding names, and the pictures of what a player
//! presses for it.
//!
//! Pure: a map and what the player holds in, a piece of a line out. The session
//! knows who holds what (`ops/prompt_ops.zig`), and `check` asks `parse`
//! whether a text names an action at all.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const local_players = @import("../runtime/local_players.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const touch_layout = @import("../project/touch_layout.zig");
const variables = @import("../components/variables.zig");
const nearest_name = @import("../util/nearest_name.zig");
const button_run = @import("button_run.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Device = player_settings.Device;
const Family = button_names.Family;
const Layout = touch_layout.Layout;
const Look = button_names.Look;
const Mark = button_names.Mark;
const Words = player_options.Words;
const Error = std.Io.Writer.Error;

/// What comes before the action's name in a binding.
pub const prefix = "action:";

/// What an action that is on nothing shows.
pub const nothing = "—";

/// Which way of an axis action is meant.
pub const End = enum { both, positive, negative };

/// What a binding asks for.
pub const Prompt = struct {
    /// An action of the map it was looked up in.
    action: *const Action,
    /// The axis that goes with it: both ways a player walks as one prompt.
    with: ?*const Action = null,
    /// Whose button, from 1.
    player: u8 = 1,
    end: End = .both,
};

/// What the player has in their hands.
pub const Hands = struct {
    /// What they touched last.
    family: Family = .keyboard,
    /// Their controller's make, for what only a controller does.
    pad: Family = .xbox,
    /// What is drawn on the glass, for a `family` of `.touch`. Null is a stick
    /// and a button for every action.
    glass: ?*const Layout = null,
    /// The other half of a controller held in one hand
    /// (`runtime/one_hand.zig`): what is only there comes after a tap of
    /// `stick`.
    turned: ?struct { map: *const ActionMap, stick: []const u8 } = null,

    /// The device they hold, then the other, for what only that one does.
    fn devices(self: *const Hands) [2]Device {
        return if (self.family.isPad()) .{ .pad, .keyboard } else .{ .keyboard, .pad };
    }

    fn familyOn(self: *const Hands, device: Device) Family {
        return if (device == .keyboard) .keyboard else if (self.family.isPad()) self.family else self.pad;
    }
};

/// Whether a binding's `name` is one of these.
pub fn isPrompt(name: []const u8) bool {
    return std.mem.startsWith(u8, name, prefix);
}

/// **What the words behind `action:` ask for**: `jump`, `jump 2` (what player
/// 2 presses), `Horizontal-` and `Horizontal+` (one end of an axis),
/// `Horizontal,Vertical` (two axes as one: a stick, or W A S D). Null when the
/// map has no such action.
pub fn parse(map: *const ActionMap, name: []const u8) ?Prompt {
    const asked = std.mem.trim(u8, name, " ");
    if (find(map, asked)) |found| return found;
    const space = std.mem.lastIndexOfScalar(u8, asked, ' ') orelse return null;
    const player = std.fmt.parseInt(u8, asked[space + 1 ..], 10) catch return null;
    if (player == 0 or player > local_players.max_players) return null;
    var found = find(map, std.mem.trimEnd(u8, asked[0..space], " ")) orelse return null;
    found.player = player;
    return found;
}

fn find(map: *const ActionMap, name: []const u8) ?Prompt {
    if (map.find(name)) |action| return .{ .action = action };
    if (name.len < 2) return null;
    if (std.mem.indexOfScalar(u8, name, ',')) |comma| {
        const across = map.find(std.mem.trim(u8, name[0..comma], " ")) orelse return null;
        const along = map.find(std.mem.trim(u8, name[comma + 1 ..], " ")) orelse return null;
        return if (across.kind == .axis and along.kind == .axis) .{ .action = across, .with = along } else null;
    }
    const end: End = switch (name[name.len - 1]) {
        '+' => .positive,
        '-' => .negative,
        else => return null,
    };
    const action = map.find(name[0 .. name.len - 1]) orelse return null;
    return if (action.kind == .axis) .{ .action = action, .end = end } else null;
}

/// A binding of a text that asks for a button and gets none.
pub const Unanswered = struct {
    /// What is written behind `action:`.
    name: []const u8,
    /// The action it is closest to, in letters.
    near: ?[]const u8 = null,

    /// ` (did you mean "jump"?)`, or nothing, for the end of a message.
    pub fn hint(self: *const Unanswered, buffer: []u8) []const u8 {
        const near = self.near orelse return "";
        return std.fmt.bufPrint(buffer, " (did you mean \"{s}\"?)", .{near}) catch "";
    }
};

/// **The first `{action:…}` of `line` that names no action of `map`**: what
/// stays on the screen as it is written, which `check` says.
pub fn unanswered(map: *const ActionMap, line: []const u8) ?Unanswered {
    var search: Search = .{ .map = map };
    variables.forEachBinding(line, &search, Search.visit);
    return search.found;
}

const Search = struct {
    map: *const ActionMap,
    found: ?Unanswered = null,

    fn visit(self: *Search, name: []const u8) void {
        if (self.found != null or !isPrompt(name)) return;
        const asked = name[prefix.len..];
        if (parse(self.map, asked) != null) return;
        var nearest: nearest_name.Nearest = .init(std.mem.trim(u8, asked, " "));
        for (self.map.slice()) |*action| nearest.consider(action.getName());
        self.found = .{ .name = asked, .near = nearest.best };
    }
};

/// **The pictures of `prompt`** for a player with `hands`: the first input it
/// has on what they hold, else on the other device, else a dash. An axis is
/// its stick, or the button of either end; a combo each step in order. `map`
/// is the player's own.
pub fn write(writer: *std.Io.Writer, map: *const ActionMap, prompt: Prompt, hands: Hands, words: Words) Error!void {
    if (hands.turned) |other| if (hands.family.isPad() and !isOnPad(prompt)) if (sameIn(other.map, prompt)) |there| if (isOnPad(there)) {
        var rest = hands;
        rest.turned = null;
        try button_run.write(writer, button_names.lookOf(other.stick, false, hands.family, words));
        return write(writer, other.map, there, rest, words);
    };
    if (prompt.with) |along| return writePair(writer, prompt.action, along, hands, words);
    if (prompt.action.trigger != .combo) return writeAction(writer, prompt.action, prompt.end, hands, words);
    var steps = std.mem.tokenizeAny(u8, prompt.action.combo.slice(), ", ");
    var first = true;
    while (steps.next()) |step| {
        if (!first) try writer.writeByte(' ');
        first = false;
        // `down+right` is two at once.
        var together = std.mem.tokenizeScalar(u8, step, '+');
        var alone = true;
        while (together.next()) |name| {
            const action = map.find(name) orelse continue;
            if (action.trigger == .combo) continue;
            if (!alone) try writer.writeByte('+');
            alone = false;
            try writeAction(writer, action, .both, hands, words);
        }
    }
}

/// `prompt` in another map of the same actions.
fn sameIn(map: *const ActionMap, prompt: Prompt) ?Prompt {
    var other = prompt;
    other.action = map.find(prompt.action.getName()) orelse return null;
    if (prompt.with) |along| other.with = map.find(along.getName()) orelse return null;
    return other;
}

/// Whether a button, a trigger or a stick is behind what `prompt` asks for.
fn isOnPad(prompt: Prompt) bool {
    for ([_]?*const Action{ prompt.action, prompt.with }) |one| {
        const action = one orelse continue;
        for (action.slice()) |*binding| {
            if (binding.source == .button) return true;
            if (binding.source == .axis and (player_settings.isStick(binding.main()) or player_settings.isTrigger(binding.main()))) return true;
        }
    }
    return false;
}

fn writeAction(writer: *std.Io.Writer, action: *const Action, end: End, hands: Hands, words: Words) Error!void {
    if (hands.family == .touch and try writeOnGlass(writer, action, end, hands.glass, words)) return;
    for (hands.devices()) |device| {
        if (try writeOn(writer, action, end, device, hands.familyOn(device), words)) return;
    }
    try writer.writeAll(nothing);
}

/// Two axes: the stick that does both once, or the four keys in the order a
/// hand lies on them, W A S D.
fn writePair(writer: *std.Io.Writer, across: *const Action, along: *const Action, hands: Hands, words: Words) Error!void {
    if (hands.family == .touch) {
        const one = onGlassStick(hands.glass, across, .both);
        const other = onGlassStick(hands.glass, along, .both);
        if (one != null and other != null) return button_run.write(writer, button_names.glassStick(.none, words));
    }
    for (hands.devices()) |device| {
        const family = hands.familyOn(device);
        const one = stickOf(across, device, words);
        const other = stickOf(along, device, words);
        if (one != null or other != null) {
            if (one) |stick| try button_run.write(writer, stick.look);
            const second = other orelse {
                _ = try writeOn(writer, along, .both, device, family, words);
                return;
            };
            if (one) |stick| {
                if (std.mem.eql(u8, stick.look.legend, second.look.legend) and stick.look.shape == second.look.shape) return;
            } else _ = try writeOn(writer, across, .both, device, family, words);
            return button_run.write(writer, second.look);
        }
        var any = false;
        for ([_]struct { action: *const Action, end: End }{
            .{ .action = along, .end = .positive },
            .{ .action = across, .end = .negative },
            .{ .action = along, .end = .negative },
            .{ .action = across, .end = .positive },
        }) |way| {
            if (try writeOn(writer, way.action, way.end, device, family, words)) any = true;
        }
        if (any) return;
    }
    try writer.writeAll(nothing);
}

/// What `action` has on one device; false when that is nothing.
fn writeOn(writer: *std.Io.Writer, action: *const Action, end: End, device: Device, family: Family, words: Words) Error!bool {
    if (action.kind == .axis) if (stickOf(action, device, words)) |whole| {
        // The mouse has no picture for one way of it.
        const one_way = end != .both and !action_map.isMouseMotion(whole.name);
        try button_run.write(writer, if (one_way) button_names.lookOf(whole.name, (end == .negative) != whole.turned, family, words) else whole.look);
        return true;
    };
    var any = false;
    for ([_]bool{ true, false }) |negative| {
        if (action.kind == .digital and negative) continue;
        if (end == .positive and negative or end == .negative and !negative) continue;
        const inputs = player_settings.inputsOf(action, .of(device, negative));
        if (inputs.count == 0) continue;
        try button_run.writeBinding(writer, &inputs.items[0], family, words);
        any = true;
    }
    return any;
}

/// What the glass has for `action`: the button drawn for it, by what is
/// written there, or the stick; false when it has neither.
fn writeOnGlass(writer: *std.Io.Writer, action: *const Action, end: End, glass: ?*const Layout, words: Words) Error!bool {
    if (glass) |layout| {
        for ([_][]const touch_layout.Button{ layout.mainButtons(), layout.topButtons() }) |row| {
            for (row) |*button| {
                if (!std.ascii.eqlIgnoreCase(button.action.slice(), action.getName())) continue;
                try button_run.write(writer, .{ .shape = .touch, .legend = button.label.slice() });
                return true;
            }
        }
    }
    if (onGlassStick(glass, action, end)) |way| {
        try button_run.write(writer, button_names.glassStick(way, words));
        return true;
    }
    if (glass != null or action.kind == .axis) return false;
    const label = touch_layout.labelFor(action.getName());
    try button_run.write(writer, .{ .shape = .touch, .legend = label.slice() });
    return true;
}

/// Which way the stick on the glass is pushed for `action`: `.none` for all of
/// it, null when it does something else.
fn onGlassStick(glass: ?*const Layout, action: *const Action, end: End) ?Mark {
    const whole = action.kind == .axis and end == .both;
    const layout = glass orelse return if (whole) .none else null;
    for (action.slice()) |*binding| {
        if (binding.isChord()) continue;
        const name = binding.getName();
        const back = (end == .negative) != (binding.sign < 0);
        const way: Mark = switch (layout.stick) {
            .none => return null,
            .left, .right => sent: {
                const axes: [2][]const u8 = if (layout.stick == .left) .{ "leftx", "lefty" } else .{ "rightx", "righty" };
                if (binding.source != .axis) continue;
                const turned = back != action.invert;
                if (std.ascii.eqlIgnoreCase(name, axes[0])) break :sent if (turned) .left else .right;
                if (std.ascii.eqlIgnoreCase(name, axes[1])) break :sent if (turned) .up else .down;
                continue;
            },
            // One of four, so the one that pushes this end.
            .dpad => sent: {
                if (binding.source != .button or (back and !whole)) continue;
                break :sent directionOf(name, &.{ "dpleft", "dpright", "dpup", "dpdown" }) orelse continue;
            },
            .keys => sent: {
                if (binding.source != .key or (back and !whole)) continue;
                const keys = &layout.stick_keys;
                break :sent directionOf(name, &.{ keys[0].slice(), keys[1].slice(), keys[2].slice(), keys[3].slice() }) orelse continue;
            },
        };
        return if (whole) .none else way;
    }
    return null;
}

/// `touch_layout.directions`' order: left, right, up, down.
fn directionOf(name: []const u8, names: *const [4][]const u8) ?Mark {
    for (names, [_]Mark{ .left, .right, .up, .down }) |known, way| {
        if (std.ascii.eqlIgnoreCase(known, name)) return way;
    }
    return null;
}

const Stick = struct {
    look: Look,
    name: []const u8,
    /// Whether the action's positive end is the stick's negative one: `-lefty`
    /// is up.
    turned: bool,
};

/// The stick, or the mouse, that is behind an axis action.
fn stickOf(action: *const Action, device: Device, words: Words) ?Stick {
    for (action.slice()) |*binding| {
        if (binding.source != .axis or binding.isChord()) continue;
        const name = binding.getName();
        const look = button_names.wholeStick(name, words) orelse continue;
        if ((look.shape == .mouse) != (device == .keyboard)) continue;
        return .{ .look = look, .name = name, .turned = (binding.sign < 0) != action.invert };
    }
    return null;
}

test {
    _ = @import("button_prompt_tests.zig");
}
