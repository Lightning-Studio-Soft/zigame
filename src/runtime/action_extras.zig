//! **What an action may say beyond its buttons** (docs/PROJECT_FORMAT.md ->
//! "Tap, hold and the others", "Contexts", "Sticks and the mouse"): when they
//! count, in which contexts, how a stick is read, and what the player's own
//! page calls it. One reader for `project.json` and one for the op, over the
//! same rules, and one writer that puts down only what is not the default.
//!
//! A value that cannot be is left at its default and noted on the action
//! (`Trouble`), so a wrong word costs its own field and never the map.
const std = @import("std");
const action_map = @import("action_map.zig");
const action_context = @import("action_context.zig");
const action_shape = @import("action_shape.zig");
const trigger_feel = @import("trigger_feel.zig");

const Action = action_map.Action;
const ActionMap = action_map.ActionMap;
const Trigger = action_map.Trigger;

/// What `zigame check` tells the author about an action.
pub const Trouble = packed struct(u8) {
    /// `trigger` is not one there is.
    trigger: bool = false,
    /// `seconds` or `delay` is not 0 … `max_seconds`.
    time: bool = false,
    /// `contexts` names one `input.contexts` has not.
    context: bool = false,
    /// `combo` is not 2 to `max_combo` names that fit.
    combo: bool = false,
    /// `reach`, `curve`, `mouse_scale`, `mouse_curve` or `round` is not one
    /// that can be.
    shape: bool = false,
    /// `label` is too long or not text, or `player` or `held` is not true or
    /// false.
    label: bool = false,
    /// `feel` is not one a trigger can have.
    feel: bool = false,
    _: u1 = 0,

    pub fn any(self: Trouble) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

/// The fields, each null when nothing was said about it.
pub const Extras = struct {
    trigger: ?Trigger = null,
    seconds: ?f32 = null,
    delay: ?f32 = null,
    combo: ?[]const []const u8 = null,
    contexts: ?[]const []const u8 = null,
    reach: ?f32 = null,
    curve: ?f32 = null,
    round: ?bool = null,
    mouse_scale: ?f32 = null,
    mouse_curve: ?f32 = null,
    label: ?[]const u8 = null,
    player: ?bool = null,
    held: ?bool = null,
    feel: ?trigger_feel.Feel = null,

    /// Whether nothing at all was said.
    pub fn isEmpty(self: *const Extras) bool {
        inline for (comptime std.meta.fieldNames(Extras)) |name| {
            if (@field(self, name) != null) return false;
        }
        return true;
    }
};

/// The most names a list in the file is read to.
const max_names: usize = 32;

/// **Write `extras` onto `action`** (only the fields it names) and answer what
/// of it cannot be; those fields keep what they had.
pub fn apply(map: *const ActionMap, action: *Action, extras: Extras) Trouble {
    var trouble: Trouble = .{};
    if (extras.combo) |names| {
        if (names.len == 0) {
            action.combo.set("");
            if (action.trigger == .combo) action.trigger = .press;
        } else if (joinCombo(names)) |text| {
            action.combo = text;
            action.trigger = .combo;
        } else trouble.combo = true;
    }
    if (extras.trigger) |trigger| action.trigger = trigger;
    if (extras.seconds) |seconds| {
        if (timeIsValid(seconds)) action.seconds = seconds else trouble.time = true;
    }
    if (extras.delay) |delay| {
        if (timeIsValid(delay)) action.delay = delay else trouble.time = true;
    }
    if (extras.contexts) |names| {
        var set: action_context.Set = 0;
        for (names) |name| {
            if (map.contexts.find(name)) |index| set |= action_context.bit(index) else trouble.context = true;
        }
        action.contexts = set;
    }
    if (extras.reach) |reach| {
        if (reach >= action_shape.min_reach and reach <= 1) action.reach = reach else trouble.shape = true;
    }
    inline for (.{ "curve", "mouse_curve" }) |field| {
        if (@field(extras, field)) |curve| {
            if (curve >= action_shape.min_curve and curve <= action_shape.max_curve) @field(action, field) = curve else trouble.shape = true;
        }
    }
    if (extras.mouse_scale) |scale| {
        if (scale >= 0 and scale <= action_shape.max_mouse_scale) action.mouse_scale = scale else trouble.shape = true;
    }
    if (extras.round) |round| action.round = round;
    if (extras.label) |label| {
        if (label.len <= action_map.max_name_len) action.label.set(label) else trouble.label = true;
    }
    if (extras.player) |player| action.player = player;
    if (extras.held) |held| action.held = held;
    if (extras.feel) |feel| action.feel = feel;
    return trouble;
}

fn timeIsValid(seconds: f32) bool {
    return seconds >= 0 and seconds <= action_map.max_seconds;
}

/// `names` as the text an action keeps ("down, right, fire"), or null when
/// they are not 2 to `max_combo` or do not fit.
fn joinCombo(names: []const []const u8) ?action_map.Text(action_map.max_combo_len) {
    if (names.len < 2 or names.len > action_map.max_combo) return null;
    var buffer: [action_map.max_combo_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (names, 0..) |name, index| {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, ',') != null) return null;
        writer.print("{s}{s}", .{ if (index == 0) "" else ", ", name }) catch return null;
    }
    var text: action_map.Text(action_map.max_combo_len) = .{};
    text.set(writer.buffered());
    return text;
}

/// The steps of a combo's text, one at a time: an action's name, or several
/// at once with `+` between them ("down+right").
pub fn comboSteps(action: *const Action) Steps {
    return .{ .rest = std.mem.tokenizeScalar(u8, action.combo.slice(), ',') };
}

pub const Steps = struct {
    rest: std.mem.TokenIterator(u8, .scalar),

    pub fn next(self: *Steps) ?[]const u8 {
        return std.mem.trim(u8, self.rest.next() orelse return null, " ");
    }
};

/// **The fields out of an action's row of `project.json`**, whatever they
/// hold: a value of the wrong kind is `Trouble`, never a map that is not read.
pub fn read(map: *const ActionMap, action: *Action, row: std.json.Value) void {
    var names: Names = .{};
    const said = gather(row, &names);
    const refused = apply(map, action, said.extras);
    action.trouble = @bitCast(@as(u8, @bitCast(said.trouble)) | @as(u8, @bitCast(refused)));
}

/// Where `gather` keeps the lists it read.
pub const Names = struct {
    combo: [max_names][]const u8 = undefined,
    contexts: [max_names][]const u8 = undefined,
};

/// What an object says, and which of it is no value the field can have.
pub const Said = struct { extras: Extras = .{}, trouble: Trouble = .{} };

/// The fields an object names (`project.json`'s row, the tool's arguments);
/// its other keys are left alone. The text is the object's own.
pub fn gather(row: std.json.Value, names: *Names) Said {
    var said: Said = .{};
    const extras = &said.extras;
    const trouble = &said.trouble;
    const object = switch (row) {
        .object => |object| object,
        else => return said,
    };
    if (object.get("trigger")) |found| {
        if (textOf(found)) |text| extras.trigger = triggerNamed(text);
        if (extras.trigger == null) trouble.trigger = true;
    }
    inline for (.{ "seconds", "delay" }) |field| {
        if (object.get(field)) |found| {
            @field(extras, field) = numberOf(found);
            if (@field(extras, field) == null) trouble.time = true;
        }
    }
    inline for (.{ "reach", "curve", "mouse_scale", "mouse_curve" }) |field| {
        if (object.get(field)) |found| {
            @field(extras, field) = numberOf(found);
            if (@field(extras, field) == null) trouble.shape = true;
        }
    }
    if (object.get("round")) |found| {
        extras.round = boolOf(found);
        if (extras.round == null) trouble.shape = true;
    }
    if (object.get("label")) |found| {
        extras.label = textOf(found);
        if (extras.label == null) trouble.label = true;
    }
    inline for (.{ "player", "held" }) |field| {
        if (object.get(field)) |found| {
            @field(extras, field) = boolOf(found);
            if (@field(extras, field) == null) trouble.label = true;
        }
    }
    if (object.get("feel")) |found| {
        extras.feel = trigger_feel.read(found);
        if (extras.feel == null) trouble.feel = true;
    }
    if (object.get("combo")) |found| {
        extras.combo = namesOf(found, &names.combo);
        if (extras.combo == null) trouble.combo = true;
    }
    if (object.get("contexts")) |found| {
        extras.contexts = namesOf(found, &names.contexts);
        if (extras.contexts == null) trouble.context = true;
    }
    return said;
}

/// The first thing `trouble` says, for a door that refuses.
pub fn describe(trouble: Trouble) []const u8 {
    if (trouble.trigger) return "trigger is press, tap, hold, double_tap, repeat, toggle or combo";
    if (trouble.time) return std.fmt.comptimePrint("seconds and delay are 0 to {d} (0 is the trigger's own time)", .{action_map.max_seconds});
    if (trouble.context) return "contexts names one that input.contexts does not have; declare it first (context)";
    if (trouble.combo) return std.fmt.comptimePrint("combo is 2 to {d} action names in order, {d} letters in all", .{ action_map.max_combo, action_map.max_combo_len });
    if (trouble.shape) return std.fmt.comptimePrint("reach is {d} to 1, curve and mouse_curve {d} to {d}, mouse_scale 0 to {d}, round true or false", .{ action_shape.min_reach, action_shape.min_curve, action_shape.max_curve, action_shape.max_mouse_scale });
    if (trouble.label) return std.fmt.comptimePrint("label is up to {d} letters, player and held true or false", .{action_map.max_name_len});
    if (trouble.feel) return trigger_feel.what_it_is;
    return "";
}

/// What of `action` is not the default, as `apply` takes it back; its text is
/// the action's and the map's own.
pub fn fieldsOf(map: *const ActionMap, action: *const Action, names: *Names) Extras {
    var extras: Extras = .{};
    // A combo says so by its list.
    if (action.trigger != .press and action.trigger != .combo) extras.trigger = action.trigger;
    if (action.seconds != 0) extras.seconds = action.seconds;
    if (action.delay != 0) extras.delay = action.delay;
    inline for (.{ "reach", "curve", "mouse_scale", "mouse_curve" }) |field| {
        if (@field(action, field) != 1) @field(extras, field) = @field(action, field);
    }
    if (action.round) extras.round = true;
    if (!action.player) extras.player = false;
    extras.held = action.held;
    if (action.feel.kind != .none) extras.feel = action.feel;
    if (action.label.len != 0) extras.label = action.label.slice();
    if (action.combo.len != 0) {
        var steps = comboSteps(action);
        var count: usize = 0;
        while (steps.next()) |step| : (count += 1) {
            if (count == action_map.max_combo) break;
            names.combo[count] = step;
        }
        extras.combo = names.combo[0..count];
    }
    if (action.contexts != 0) {
        var count: usize = 0;
        for (map.contexts.slice(), 0..) |*context, index| {
            if (action.contexts & action_context.bit(index) == 0) continue;
            names.contexts[count] = context.name.slice();
            count += 1;
        }
        extras.contexts = names.contexts[0..count];
    }
    return extras;
}

/// `fieldsOf` with the text `allocator`'s own (`free`).
pub fn taken(allocator: std.mem.Allocator, map: *const ActionMap, action: *const Action) error{OutOfMemory}!Extras {
    var names: Names = .{};
    const found = fieldsOf(map, action, &names);
    var extras = found;
    extras.label = null;
    extras.combo = null;
    extras.contexts = null;
    errdefer free(allocator, extras);
    if (found.label) |label| extras.label = try allocator.dupe(u8, label);
    if (found.combo) |list| extras.combo = try ownNames(allocator, list);
    if (found.contexts) |list| extras.contexts = try ownNames(allocator, list);
    return extras;
}

/// Release what `taken` made.
pub fn free(allocator: std.mem.Allocator, extras: Extras) void {
    if (extras.label) |label| allocator.free(label);
    inline for (.{ extras.combo, extras.contexts }) |list| {
        if (list) |names| {
            for (names) |name| allocator.free(name);
            allocator.free(names);
        }
    }
}

fn ownNames(allocator: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const out = try allocator.alloc([]const u8, names.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |name| allocator.free(name);
        allocator.free(out);
    }
    for (names, out) |name, *slot| {
        slot.* = try allocator.dupe(u8, name);
        filled += 1;
    }
    return out;
}

/// The trigger called `text` (`double tap` is `double_tap`), or null.
pub fn triggerNamed(text: []const u8) ?Trigger {
    for (std.enums.values(Trigger)) |trigger| {
        if (std.ascii.eqlIgnoreCase(text, @tagName(trigger))) return trigger;
    }
    if (std.ascii.eqlIgnoreCase(text, "double tap") or std.ascii.eqlIgnoreCase(text, "double-tap")) return .double_tap;
    return null;
}

fn textOf(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn boolOf(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |flag| flag,
        else => null,
    };
}

fn numberOf(value: std.json.Value) ?f32 {
    const number: f64 = switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |float| float,
        else => return null,
    };
    return if (std.math.isFinite(number) and @abs(number) < 1e9) @floatCast(number) else null;
}

/// A list of names, or one name alone; null for anything else or too many.
fn namesOf(value: std.json.Value, out: *[max_names][]const u8) ?[]const []const u8 {
    switch (value) {
        .string => |text| {
            out[0] = text;
            return out[0..1];
        },
        .array => |list| {
            if (list.items.len > out.len) return null;
            for (list.items, out[0..list.items.len]) |item, *slot| slot.* = textOf(item) orelse return null;
            return out[0..list.items.len];
        },
        else => return null,
    }
}

/// **The fields as `project.json` keeps them**: only those that are not the
/// default, so an action that uses none of this is the row it always was.
pub fn write(jws: *std.json.Stringify, map: *const ActionMap, action: *const Action) std.json.Stringify.Error!void {
    var names: Names = .{};
    var extras = fieldsOf(map, action, &names);
    // The list of the player's controls has said it (`writeControls`).
    if (map.controls.given) extras.player = null;
    try writeFields(jws, extras);
}

/// The fields somebody named, one member each, into an object that is open.
pub fn writeFields(jws: *std.json.Stringify, extras: Extras) std.json.Stringify.Error!void {
    if (extras.trigger) |trigger| {
        try jws.objectField("trigger");
        try jws.write(@tagName(trigger));
    }
    if (extras.combo) |list| {
        try jws.objectField("combo");
        try jws.write(list);
    }
    inline for (.{ "seconds", "delay" }) |field| {
        if (@field(extras, field)) |value| {
            try jws.objectField(field);
            try writeNumber(jws, value);
        }
    }
    if (extras.contexts) |list| {
        try jws.objectField("contexts");
        try jws.write(list);
    }
    inline for (.{ "reach", "curve", "mouse_scale", "mouse_curve" }) |field| {
        if (@field(extras, field)) |value| {
            try jws.objectField(field);
            try writeNumber(jws, value);
        }
    }
    if (extras.round) |round| {
        try jws.objectField("round");
        try jws.write(round);
    }
    if (extras.label) |label| {
        try jws.objectField("label");
        try jws.write(label);
    }
    if (extras.held) |held| {
        try jws.objectField("held");
        try jws.write(held);
    }
    if (extras.player) |player| {
        try jws.objectField("player");
        try jws.write(player);
    }
    if (extras.feel) |*feel| {
        try jws.objectField("feel");
        try trigger_feel.write(jws, feel);
    }
}

/// The same in a line for a person: `hold 0.4 s, on_foot + swimming, curve 2`.
pub fn writeWords(writer: *std.Io.Writer, extras: Extras) std.Io.Writer.Error!void {
    var first = true;
    if (extras.trigger) |trigger| {
        try separate(writer, &first);
        try writer.print("{t}", .{trigger});
    }
    if (extras.combo) |list| {
        try separate(writer, &first);
        try writer.writeAll("combo");
        for (list, 0..) |step, index| try writer.print("{s}{s}", .{ if (index == 0) " " else " > ", step });
    }
    if (extras.seconds) |seconds| {
        try writer.print("{s}{d} s", .{ if (first) "" else " ", seconds });
        first = false;
    }
    if (extras.delay) |delay| {
        try separate(writer, &first);
        try writer.print("again after {d} s", .{delay});
    }
    if (extras.contexts) |list| {
        try separate(writer, &first);
        for (list, 0..) |name, index| try writer.print("{s}{s}", .{ if (index == 0) "in " else " + ", name });
    }
    inline for (.{ "reach", "curve", "mouse_scale", "mouse_curve" }) |field| {
        if (@field(extras, field)) |value| {
            try separate(writer, &first);
            try writer.print("{s} {d}", .{ field, value });
        }
    }
    if (extras.round orelse false) {
        try separate(writer, &first);
        try writer.writeAll("round");
    }
    if (extras.held) |held| {
        try separate(writer, &first);
        try writer.writeAll(if (held) "kept down" else "not kept down");
    }
    if (extras.player) |player| if (!player) {
        try separate(writer, &first);
        try writer.writeAll("not the player's to change");
    };
    if (extras.feel) |feel| {
        try separate(writer, &first);
        try writer.print("trigger feels {s}", .{switch (feel.kind) {
            .none => "like any other",
            .resist => "heavy",
            .weapon => "like a gun's",
            .buzz => "alive",
        }});
    }
}

fn separate(writer: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
    if (!first.*) try writer.writeAll(", ");
    first.* = false;
}

/// **`input.contexts` as `project.json` keeps it**, or nothing when there are
/// none.
pub fn writeContexts(jws: *std.json.Stringify, contexts: *const action_context.Contexts) std.json.Stringify.Error!void {
    if (contexts.count == 0) return;
    try jws.objectField(action_map.contexts_key);
    try jws.beginArray();
    for (contexts.slice()) |*row| {
        try jws.beginObject();
        try jws.objectField("name");
        try jws.write(row.name.slice());
        if (row.priority != 0) {
            try jws.objectField("priority");
            try jws.write(row.priority);
        }
        inline for (.{ "on", "alone", "menus" }) |field| {
            if (@field(row, field)) {
                try jws.objectField(field);
                try jws.write(true);
            }
        }
        try jws.endObject();
    }
    try jws.endArray();
}

/// **The player's controls as `project.json` keeps them**, in the map's order:
/// nothing where the project names none.
pub fn writeControls(jws: *std.json.Stringify, map: *const ActionMap) std.json.Stringify.Error!void {
    if (!map.controls.given) return;
    try jws.objectField(action_map.controls_key);
    try jws.beginArray();
    for (map.slice()) |*action| {
        if (action.player and !action_map.isMenuAction(action.getName())) try jws.write(action.getName());
    }
    // A slip of the pen stays for `zigame check` to say.
    if (map.controls.unknown.len > 0) try jws.write(map.controls.unknown.slice());
    try jws.endArray();
}

/// `value` as it was written by hand: 0.15, not the 0.15000000596046448 an
/// f32 is when it is widened first.
pub fn writeNumber(jws: *std.json.Stringify, value: f32) std.json.Stringify.Error!void {
    if (std.math.isFinite(value)) try jws.print("{d}", .{value}) else try jws.write(0);
}

test {
    _ = @import("action_extras_tests.zig");
}
