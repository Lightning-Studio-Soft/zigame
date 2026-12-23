//! **What a player may set for themselves** (docs/CONTROLS.md): the one
//! table every door reads. The settings page, a `Setting` widget, the file
//! beside the saves, `zigame player`, the `player_settings` tool and
//! `zigame.player` all know an option by its name here, so a new one is a row
//! in `table` and the place that acts on it.
//!
//! Pure: names, words and numbers. An option's value is a number whatever its
//! kind: a switch 0 or 1, a choice its place in the list, anything else
//! itself. The default is always the game as its maker left it.
const std = @import("std");

/// Every option, in the order the pages and the file list them.
pub const Option = enum {
    look_mouse,
    look_stick,
    look_invert_y,
    look_invert_x,
    sticks_swapped,
    sticks_dead_zone,
    touch_size,
    touch_opacity,
    touch_mirrored,
    pad_rumble,
    pad_triggers,
    pad_light,
    gyro_aim,
    gyro_speed,
    hold_once,
    hold_timing,
    one_hand,
    game_speed,
    text_size,
    colors,
    colors_strength,
    shake,
    flash,
    subtitles,
    subtitles_size,
    subtitles_background,
    subtitles_speaker,
    subtitles_direction,
    read_aloud,

    /// Its row in the table.
    pub fn info(self: Option) *const Info {
        return &table[@backingInt(self)];
    }
};

pub const count = std.enums.values(Option).len;

/// How a value is written, said and changed.
pub const Kind = union(enum) {
    toggle,
    number: Number,
    /// One of a few, by the word the file has and the words a page says.
    choice: []const Choice,
};

pub const Number = struct {
    min: f32,
    max: f32,
    /// One press of left or right.
    step: f32,
    unit: Unit = .percent,
};

pub const Unit = enum {
    /// 1.2 is said `120%`.
    percent,
    /// 1.5 is said `1.5x`.
    times,
};

pub const Choice = struct {
    word: []const u8,
    said: []const u8,
};

/// Which page of the player's settings an option is on
/// (`components/settings_page.zig` has the pages).
pub const Group = enum {
    controller,
    looking,
    touch,
    timing,
    seeing,
    hearing,
};

/// Whose an option is.
pub const Scope = enum {
    /// Each player at this machine has their own.
    player,
    /// The picture, the sound and the clock are one for everybody here:
    /// player 1's is the machine's.
    machine,
};

pub const Info = struct {
    option: Option,
    /// As the file, the commands and a binding name it: `look.mouse`.
    name: []const u8,
    /// What a page calls it, unless the game's `strings.json` has
    /// `options.<name>`.
    label: []const u8,
    /// A line of help under the page (`options.<name>.hint`).
    hint: []const u8,
    kind: Kind,
    default: f32,
    group: Group,
    scope: Scope = .player,
};

const switch_on: Kind = .toggle;
const share: Kind = .{ .number = .{ .min = 0, .max = 1, .step = 0.1 } };
const speed: Kind = .{ .number = .{ .min = 0.1, .max = 5, .step = 0.1, .unit = .times } };

/// The table, a row for each `Option` in its order (checked below).
pub const table = [_]Info{
    .{ .option = .look_mouse, .name = "look.mouse", .label = "Mouse speed", .hint = "How far looking turns for the same movement of the mouse.", .kind = speed, .default = 1, .group = .looking },
    .{ .option = .look_stick, .name = "look.stick", .label = "Stick speed", .hint = "How fast looking turns with the stick all the way over.", .kind = speed, .default = 1, .group = .looking },
    .{ .option = .look_invert_y, .name = "look.invert_y", .label = "Look up and down reversed", .hint = "Pushing up looks down, as in a plane.", .kind = switch_on, .default = 0, .group = .looking },
    .{ .option = .look_invert_x, .name = "look.invert_x", .label = "Look left and right reversed", .hint = "Pushing left looks right.", .kind = switch_on, .default = 0, .group = .looking },
    .{ .option = .sticks_swapped, .name = "sticks.swapped", .label = "Sticks change places", .hint = "The left stick does what the right one did, and the other way round.", .kind = switch_on, .default = 0, .group = .controller },
    .{ .option = .sticks_dead_zone, .name = "sticks.dead_zone", .label = "Stick dead zone", .hint = "How far a stick moves before it counts, for a worn stick that drifts.", .kind = .{ .number = .{ .min = 0, .max = 0.6, .step = 0.05 } }, .default = 0, .group = .controller },
    .{ .option = .touch_size, .name = "touch.size", .label = "Touch buttons' size", .hint = "How large the buttons on the glass are.", .kind = .{ .number = .{ .min = 0.6, .max = 2, .step = 0.1 } }, .default = 1, .group = .touch },
    .{ .option = .touch_opacity, .name = "touch.opacity", .label = "Touch buttons' strength", .hint = "How clearly the buttons on the glass are drawn.", .kind = .{ .number = .{ .min = 0.2, .max = 1, .step = 0.1 } }, .default = 1, .group = .touch },
    .{ .option = .touch_mirrored, .name = "touch.mirrored", .label = "Touch buttons on the left", .hint = "The stick on the right and the buttons on the left.", .kind = switch_on, .default = 0, .group = .touch },
    .{ .option = .pad_rumble, .name = "pad.rumble", .label = "Rumble", .hint = "How strongly the controller shakes.", .kind = share, .default = 1, .group = .controller },
    .{ .option = .pad_triggers, .name = "pad.triggers", .label = "Trigger resistance", .hint = "Triggers that push back, on a controller that can.", .kind = switch_on, .default = 1, .group = .controller },
    .{ .option = .pad_light, .name = "pad.light", .label = "Controller light", .hint = "The colour of the light on a controller that has one.", .kind = switch_on, .default = 1, .group = .controller },
    .{ .option = .gyro_aim, .name = "gyro.aim", .label = "Aim by tilting", .hint = "Turning the controller looks around, on one that feels it.", .kind = .{ .choice = &.{ .{ .word = "off", .said = "Off" }, .{ .word = "aiming", .said = "While aiming" }, .{ .word = "always", .said = "Always" } } }, .default = 0, .group = .looking },
    .{ .option = .gyro_speed, .name = "gyro.speed", .label = "Tilt speed", .hint = "How far looking turns for the same tilt of the controller.", .kind = speed, .default = 1, .group = .looking },
    .{ .option = .hold_once, .name = "hold.once", .label = "Press instead of holding", .hint = "What has to be held down stays on from one press to the next.", .kind = switch_on, .default = 0, .group = .timing },
    .{ .option = .hold_timing, .name = "hold.timing", .label = "Time for a press", .hint = "How long a tap, a double tap or a series of buttons may take.", .kind = .{ .number = .{ .min = 1, .max = 4, .step = 0.25, .unit = .times } }, .default = 1, .group = .timing },
    .{ .option = .one_hand, .name = "one_hand", .label = "One hand", .hint = "The whole game on one side of the controller, or of the keyboard.", .kind = .{ .choice = &.{ .{ .word = "off", .said = "Off" }, .{ .word = "left", .said = "Left hand" }, .{ .word = "right", .said = "Right hand" } } }, .default = 0, .group = .timing },
    .{ .option = .game_speed, .name = "game.speed", .label = "Game speed", .hint = "The whole game slower, for more time to act. Not in a network match.", .kind = .{ .number = .{ .min = 0.5, .max = 1, .step = 0.05 } }, .default = 1, .group = .timing, .scope = .machine },
    .{ .option = .text_size, .name = "text.size", .label = "Text and icons", .hint = "The size of words and pictures on every screen.", .kind = .{ .number = .{ .min = 1, .max = 2, .step = 0.1 } }, .default = 1, .group = .seeing, .scope = .machine },
    .{ .option = .colors, .name = "colors", .label = "Colours", .hint = "Moves colours that look alike apart.", .kind = .{ .choice = &.{ .{ .word = "off", .said = "As they are" }, .{ .word = "protan", .said = "Hard to see red" }, .{ .word = "deutan", .said = "Hard to see green" }, .{ .word = "tritan", .said = "Hard to see blue" }, .{ .word = "contrast", .said = "Stronger contrast" } } }, .default = 0, .group = .seeing, .scope = .machine },
    .{ .option = .colors_strength, .name = "colors.strength", .label = "How much", .hint = "How far the colours are moved.", .kind = share, .default = 1, .group = .seeing, .scope = .machine },
    .{ .option = .shake, .name = "shake", .label = "Camera shake", .hint = "How much the picture shakes; at 0% it holds still.", .kind = share, .default = 1, .group = .seeing, .scope = .machine },
    .{ .option = .flash, .name = "flash", .label = "Flashes", .hint = "How bright sudden flashes are; at 0% there are none.", .kind = share, .default = 1, .group = .seeing, .scope = .machine },
    .{ .option = .subtitles, .name = "subtitles", .label = "Subtitles", .hint = "What is said and what is heard, in words.", .kind = switch_on, .default = 1, .group = .hearing, .scope = .machine },
    .{ .option = .subtitles_size, .name = "subtitles.size", .label = "Subtitle size", .hint = "How large the subtitles are.", .kind = .{ .number = .{ .min = 1, .max = 2, .step = 0.25 } }, .default = 1, .group = .hearing, .scope = .machine },
    .{ .option = .subtitles_background, .name = "subtitles.background", .label = "Behind the subtitles", .hint = "How dark the box behind the words is.", .kind = share, .default = 0.6, .group = .hearing, .scope = .machine },
    .{ .option = .subtitles_speaker, .name = "subtitles.speaker", .label = "Who speaks", .hint = "The speaker's name before the words.", .kind = switch_on, .default = 1, .group = .hearing, .scope = .machine },
    .{ .option = .subtitles_direction, .name = "subtitles.direction", .label = "Where it comes from", .hint = "An arrow to a voice or a sound that is out of the picture.", .kind = switch_on, .default = 1, .group = .hearing, .scope = .machine },
    .{ .option = .read_aloud, .name = "read_aloud", .label = "Read menus aloud", .hint = "The system's own voice says what is under the cursor.", .kind = switch_on, .default = 0, .group = .hearing, .scope = .machine },
};

comptime {
    if (table.len != count) @compileError("player_options.table needs a row for every Option");
    for (table, 0..) |row, index| {
        if (@backingInt(row.option) != index) @compileError("player_options.table is out of order at " ++ row.name);
    }
}

/// The option called `name`, or null.
pub fn named(name: []const u8) ?Option {
    for (&table) |*row| {
        if (std.ascii.eqlIgnoreCase(row.name, name)) return row.option;
    }
    return null;
}

/// Every option's value. Copied freely: it is a row of numbers.
pub const Values = struct {
    values: [count]f32 = defaults,

    const defaults: [count]f32 = blk: {
        var out: [count]f32 = undefined;
        for (table, &out) |row, *value| value.* = row.default;
        break :blk out;
    };

    pub fn get(self: *const Values, option: Option) f32 {
        return self.values[@backingInt(option)];
    }

    /// Whether a switch is on.
    pub fn on(self: *const Values, option: Option) bool {
        return self.get(option) != 0;
    }

    /// The word of a choice.
    pub fn word(self: *const Values, option: Option) []const u8 {
        const choices = option.info().kind.choice;
        return choices[placeOf(self.get(option), choices.len)].word;
    }

    /// Set one, held to what it may be (`held`).
    pub fn set(self: *Values, option: Option, value: f32) void {
        self.values[@backingInt(option)] = held(option, value);
    }

    pub fn isDefault(self: *const Values, option: Option) bool {
        return self.get(option) == option.info().default;
    }

    /// Whether the game is as its maker left it.
    pub fn untouched(self: *const Values) bool {
        return std.mem.eql(f32, &self.values, &defaults);
    }

    /// Every option of `group` as its maker left it.
    pub fn reset(self: *Values, group: ?Group) void {
        for (&table) |*row| {
            if (group == null or group.? == row.group) self.set(row.option, row.default);
        }
    }

    /// One press of left (−1) or right (+1): a number moves by its step, a
    /// choice to the next and round again, a switch over.
    pub fn step(self: *Values, option: Option, direction: i8) void {
        const now = self.get(option);
        const by: f32 = @floatFromInt(direction);
        switch (option.info().kind) {
            .toggle => self.set(option, if (now == 0) 1 else 0),
            .number => |number| self.set(option, @round(now / number.step + by) * number.step),
            .choice => |choices| {
                const length: i32 = @intCast(choices.len);
                const place: i32 = @intCast(placeOf(now, choices.len));
                self.set(option, @floatFromInt(@mod(place + direction, length)));
            },
        }
    }
};

/// Which of `length` choices a value is.
pub fn placeOf(value: f32, length: usize) usize {
    return @min(@as(usize, @intFromFloat(@max(value, 0))), length - 1);
}

/// `value` as the option can have it: inside its limits, a whole number for a
/// switch or a choice, the default for what is no number.
pub fn held(option: Option, value: f32) f32 {
    const row = option.info();
    if (!std.math.isFinite(value)) return row.default;
    return switch (row.kind) {
        .toggle => if (value != 0) 1 else 0,
        .number => |number| tidy(std.math.clamp(value, number.min, number.max)),
        .choice => |choices| std.math.clamp(@floor(value), 0, @as(f32, @floatFromInt(choices.len - 1))),
    };
}

/// A number to a thousandth, so ten steps of 0.1 are 1 and not 1.0000001.
fn tidy(value: f32) f32 {
    return @floatCast(@round(@as(f64, value) * 1000) / 1000);
}

/// How far along a number is, 0 … 1, for a bar; a switch is all or nothing.
pub fn shareOf(option: Option, value: f32) f32 {
    return switch (option.info().kind) {
        .toggle => if (value != 0) 1 else 0,
        .number => |number| std.math.clamp((value - number.min) / (number.max - number.min), 0, 1),
        .choice => |choices| if (choices.len < 2) 0 else value / @as(f32, @floatFromInt(choices.len - 1)),
    };
}

/// The value `share` along a number, to the nearest step (a click on its bar).
pub fn atShare(option: Option, along: f32) f32 {
    return switch (option.info().kind) {
        .number => |number| held(option, @round((number.min + along * (number.max - number.min)) / number.step) * number.step),
        .toggle => if (along >= 0.5) 1 else 0,
        .choice => |choices| held(option, @round(along * @as(f32, @floatFromInt(choices.len - 1)))),
    };
}

/// Words a page needs that a game may say in its own language.
pub const Words = struct {
    ctx: ?*const anyopaque = null,
    /// The game's line for a key of `strings.json`, or null.
    lookup: ?*const fn (ctx: ?*const anyopaque, key: []const u8) ?[]const u8 = null,
    /// What this person's keyboard has printed on the key the map calls
    /// `name`, or null when that is its name (`button_names.Prints`).
    printed: ?*const fn (ctx: ?*const anyopaque, name: []const u8) ?[]const u8 = null,

    /// The game's line for `key`, else `english`.
    pub fn say(self: Words, key: []const u8, english: []const u8) []const u8 {
        const find = self.lookup orelse return english;
        return find(self.ctx, key) orelse english;
    }

    /// What is printed on the key the map calls `name`.
    pub fn printedOn(self: Words, name: []const u8) []const u8 {
        const find = self.printed orelse return name;
        return find(self.ctx, name) orelse name;
    }

    /// `say` for a key made of two parts.
    pub fn sayOf(self: Words, comptime prefix: []const u8, name: []const u8, comptime suffix: []const u8, english: []const u8) []const u8 {
        var buffer: [96]u8 = undefined;
        const key = std.fmt.bufPrint(&buffer, prefix ++ "{s}" ++ suffix, .{name}) catch return english;
        return self.say(key, english);
    }
};

/// What a page calls the option.
pub fn labelOf(option: Option, words: Words) []const u8 {
    const row = option.info();
    return words.sayOf("options.", row.name, "", row.label);
}

/// The page's line of help on it.
pub fn hintOf(option: Option, words: Words) []const u8 {
    const row = option.info();
    return words.sayOf("options.", row.name, ".hint", row.hint);
}

/// The value as a page says it: `120%`, `1.5x`, `On`, `Hard to see green`.
pub fn sayValue(option: Option, value: f32, words: Words, buffer: []u8) []const u8 {
    switch (option.info().kind) {
        .toggle => return if (value != 0) words.say("options.on", "On") else words.say("options.off", "Off"),
        .choice => |choices| {
            const choice = choices[placeOf(value, choices.len)];
            var name: [64]u8 = undefined;
            const key = std.fmt.bufPrint(&name, "{s}.{s}", .{ option.info().name, choice.word }) catch return choice.said;
            return words.sayOf("options.", key, "", choice.said);
        },
        .number => |number| return switch (number.unit) {
            .percent => std.fmt.bufPrint(buffer, "{d:.0}%", .{@as(f64, value) * 100}),
            .times => std.fmt.bufPrint(buffer, "{d}x", .{value}),
        } catch "",
    }
}

// ─── As text ───────────────────────────────────────────────────────────────

/// `text` as a value of `option`: `on`, `off`, `true`, a choice's word, a
/// number, `120%` or `1.5x`. Null when it is none.
pub fn parseValue(option: Option, text: []const u8) ?f32 {
    const said = std.mem.trim(u8, text, " \t");
    if (said.len == 0) return null;
    switch (option.info().kind) {
        .toggle => {
            for ([_][]const u8{ "on", "true", "yes", "1" }) |word| if (std.ascii.eqlIgnoreCase(said, word)) return 1;
            for ([_][]const u8{ "off", "false", "no", "0" }) |word| if (std.ascii.eqlIgnoreCase(said, word)) return 0;
            return null;
        },
        .choice => |choices| {
            for (choices, 0..) |choice, place| if (std.ascii.eqlIgnoreCase(said, choice.word)) return @floatFromInt(place);
            return null;
        },
        .number => |number| {
            const percent = said[said.len - 1] == '%';
            const digits = if (percent or said[said.len - 1] == 'x') said[0 .. said.len - 1] else said;
            const parsed = std.fmt.parseFloat(f32, digits) catch return null;
            const value = if (percent) parsed / 100 else parsed;
            if (!(value >= number.min - 1e-4 and value <= number.max + 1e-4)) return null;
            return held(option, value);
        },
    }
}

/// What `parseValue` takes, for an error message.
pub fn describe(option: Option, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    switch (option.info().kind) {
        .toggle => writer.writeAll("on or off") catch {},
        .choice => |choices| for (choices, 0..) |choice, place| {
            writer.print("{s}{s}", .{ if (place == 0) "" else if (place + 1 == choices.len) " or " else ", ", choice.word }) catch break;
        },
        .number => |number| writer.print("a number from {d} to {d}", .{ number.min, number.max }) catch {},
    }
    return writer.buffered();
}

/// The value as the file has it: a boolean, a word, a number.
pub fn writeValue(jws: *std.json.Stringify, option: Option, value: f32) std.json.Stringify.Error!void {
    switch (option.info().kind) {
        .toggle => try jws.write(value != 0),
        .choice => |choices| try jws.write(choices[placeOf(value, choices.len)].word),
        // The shortest digits that are this number: 1.2, not 1.2000000476837158.
        .number => {
            try jws.beginWriteRaw();
            try jws.writer.print("{d}", .{value});
            jws.endWriteRaw();
        },
    }
}

/// One value out of the file, or null when it is not one of the option's.
pub fn readValue(option: Option, value: std.json.Value) ?f32 {
    return switch (value) {
        .bool => |flag| if (option.info().kind == .toggle) @floatFromInt(@intFromBool(flag)) else null,
        .string => |text| parseValue(option, text),
        .integer => |whole| fromNumber(option, @floatFromInt(whole)),
        .float => |number| fromNumber(option, @floatCast(number)),
        else => null,
    };
}

fn fromNumber(option: Option, number: f32) ?f32 {
    if (option.info().kind != .number or !std.math.isFinite(number)) return null;
    return held(option, number);
}

test {
    _ = @import("player_options_tests.zig");
}
