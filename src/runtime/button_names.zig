//! **What a button is called, and what is printed on it**, on the device in the
//! player's hands (docs/CONTROLS.md → "Button prompts").
//!
//! The input map names a controller's buttons by where they are (`south`),
//! because that is what a thumb knows. What is printed there differs from one
//! maker to the next: the same button is A, a cross or B. So is a key's: the
//! map says `Return`, the key says Enter.
//!
//! Every answer is a `Look`: a shape (a key, a round button, a trigger, a
//! stick), what is on it (letters, or a `Mark` drawn as lines), and the words a
//! sentence uses. `ui/button_marks.zig` puts one into a line of text and the
//! painters draw it. The words go through the game's `strings.json`
//! (`buttons.enter`), so a game says them in its own languages.
const std = @import("std");
const action_map = @import("action_map.zig");
const action_shape = @import("action_shape.zig");
const player_options = @import("player_options.zig");

const Binding = action_map.Binding;
const Words = player_options.Words;

/// What the player holds, by what is printed on it.
pub const Family = enum(u8) {
    keyboard = 0,
    xbox = 1,
    playstation = 2,
    nintendo = 3,
    deck = 4,
    /// The buttons a game draws on the glass.
    touch = 5,

    /// Whether it is a controller of some make.
    pub fn isPad(self: Family) bool {
        return switch (self) {
            .xbox, .playstation, .nintendo, .deck => true,
            .keyboard, .touch => false,
        };
    }
};

/// **The make of a controller by the name it gives itself** (`Controller.
/// name`): what the system's driver says, which is also what a recording has.
/// One nobody knows has the letters most of them have.
pub fn familyOfName(name: []const u8) Family {
    const known = [_]struct { word: []const u8, family: Family }{
        .{ .word = "steam deck", .family = .deck },
        .{ .word = "steam virtual", .family = .deck },
        .{ .word = "playstation", .family = .playstation },
        .{ .word = "dualsense", .family = .playstation },
        .{ .word = "dualshock", .family = .playstation },
        .{ .word = "ps3", .family = .playstation },
        .{ .word = "ps4", .family = .playstation },
        .{ .word = "ps5", .family = .playstation },
        .{ .word = "nintendo", .family = .nintendo },
        .{ .word = "switch", .family = .nintendo },
        .{ .word = "joy-con", .family = .nintendo },
        .{ .word = "gamecube", .family = .nintendo },
    };
    for (known) |row| if (std.ascii.findIgnoreCase(name, row.word) != null) return row.family;
    // What Sony's own say on some systems; Microsoft's always say Xbox first.
    if (std.ascii.eqlIgnoreCase(name, "Wireless Controller")) return .playstation;
    return .xbox;
}

/// The outline of a button's picture.
pub const Shape = enum(u8) {
    /// A key's cap.
    key = 0,
    /// One of the four round buttons under the right thumb.
    face = 1,
    /// The small buttons in the middle.
    small = 2,
    shoulder = 3,
    trigger = 4,
    /// A stick, `mark` the way it is pushed.
    stick = 5,
    /// A stick pressed in.
    click = 6,
    /// The cross, `mark` the arm that is pressed.
    dpad = 7,
    /// A mouse, `mark` the button.
    mouse = 8,
    /// A button on the glass.
    touch = 9,
    /// No button: an arrow as large as a letter, `mark` the way it points
    /// (where a voice comes from, `ui/subtitle_box.zig`).
    arrow = 10,
};

/// What is drawn on a button that has no letters.
pub const Mark = enum(u8) {
    none = 0,
    cross = 1,
    circle = 2,
    square = 3,
    triangle = 4,
    up = 5,
    down = 6,
    left = 7,
    right = 8,
    /// Three lines, one over the other.
    lines = 9,
    /// Two windows, one behind the other.
    windows = 10,
    plus = 11,
    minus = 12,
    /// An arrow leaving a tray.
    share = 13,
    home = 14,
    /// The three buttons of a mouse and its wheel.
    left_button = 15,
    right_button = 16,
    middle_button = 17,
    wheel_up = 18,
    wheel_down = 19,
    /// The wheel, turned either way.
    wheel = 20,
};

/// One button as a picture and in words.
pub const Look = struct {
    shape: Shape = .key,
    mark: Mark = .none,
    /// The letters on it. A sign has none, but for a stick's (which one it is)
    /// and a small button's (its name, which is not painted).
    legend: []const u8 = "",
    /// What a sentence calls it, and what is read aloud.
    word: []const u8 = "",
};

/// **How `name`, an input the map names, looks on `family`.** `negative` is the
/// other way of a stick (`-lefty` is up, as every pad reports it: down is
/// positive). A name nobody knows is a key with that name on it.
pub fn lookOf(name: []const u8, negative: bool, family: Family, words: Words) Look {
    if (action_shape.heldStick(name)) |stick| return lookOf(stick, negative, family, words);
    if (stickLook(name, negative, words)) |look| return look;
    if (action_shape.isMotion(name)) return tilt(words);
    for (&pad_buttons) |*button| {
        if (!std.ascii.eqlIgnoreCase(button.name, name)) continue;
        const print = button.on(family);
        const said = if (print.key.len == 0) print.word else words.sayOf("buttons.", print.key, "", print.word);
        return .{ .shape = button.shape, .mark = print.mark, .legend = if (print.mark == .none) said else if (button.shape == .small) print.word else "", .word = said };
    }
    for (&mouse_buttons) |*button| {
        if (!std.ascii.eqlIgnoreCase(button.name, name)) continue;
        const mark = if (negative and button.mark == .wheel_up) Mark.wheel_down else button.mark;
        const key = if (mark == .wheel_down) "wheel_down" else button.key;
        const word = if (mark == .wheel_down) "Wheel down" else button.word;
        return .{ .shape = .mouse, .mark = mark, .word = words.sayOf("buttons.", key, "", word) };
    }
    for (&keys) |*key| {
        if (!std.ascii.eqlIgnoreCase(key.name, name)) continue;
        const said = words.sayOf("buttons.", key.key, "", key.word);
        return .{ .shape = .key, .mark = key.mark, .legend = if (key.mark == .none) said else "", .word = said };
    }
    const printed = words.printedOn(name);
    return .{ .shape = .key, .legend = printed, .word = printed };
}

/// **What is printed on this person's keys**, where that is not what the map
/// calls them. A browser says where a key is, and the map's name for it is
/// what a US keyboard has there; on a French one there is a Z in W's place. A
/// native build names a key by its print and leaves this empty.
pub const Prints = struct {
    rows: [max_rows]Row = undefined,
    count: u8 = 0,

    /// More than a keyboard has keys with one character on them.
    pub const max_rows = 64;
    const Row = struct {
        name: u8,
        print: [4]u8,
        print_len: u8,
    };

    /// `character` is on the key the map calls `name`. Only a key that is
    /// named by one character has another there; a digit keeps its digit,
    /// which is on the key whatever a press of it alone types.
    pub fn set(self: *Prints, name: []const u8, character: u21) void {
        if (name.len != 1 or std.ascii.isDigit(name[0]) or !isPrint(character)) return;
        const key = std.ascii.toUpper(name[0]);
        var row: Row = .{ .name = key, .print = undefined, .print_len = 0 };
        row.print_len = std.unicode.utf8Encode(character, &row.print) catch return;
        for (self.rows[0..self.count]) |*known| {
            if (known.name != key) continue;
            known.* = row;
            return;
        }
        if (self.count == max_rows) return;
        self.rows[self.count] = row;
        self.count += 1;
    }

    /// What is on the key called `name`, or null when nobody said.
    pub fn of(self: *const Prints, name: []const u8) ?[]const u8 {
        if (name.len != 1) return null;
        const key = std.ascii.toUpper(name[0]);
        for (self.rows[0..self.count]) |*known| if (known.name == key) return known.print[0..known.print_len];
        return null;
    }

    /// No space, no sign that changes the one before it, nothing a font keeps
    /// for itself.
    fn isPrint(character: u21) bool {
        return switch (character) {
            0...0x20, 0x7f...0xa0, 0xad, 0x300...0x36f, 0x2000...0x200f, 0x2028...0x202f, 0xd800...0xf8ff, 0xfe00...0xfe0f, 0xfeff, 0xfff0...0xffff => false,
            else => character < 0x10000,
        };
    }
};

/// The look of the input that sets `binding` off; a chord's others are
/// `lookOf(binding.held(index), …)`.
pub fn lookOfBinding(binding: *const Binding, family: Family, words: Words) Look {
    return lookOf(binding.main(), binding.source == .axis and binding.sign < 0, family, words);
}

/// **A binding in words**: `Space`, `Ctrl + S`, `Cross`, `Left stick up`.
pub fn say(binding: *const Binding, family: Family, words: Words, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (0..binding.cut_count) |index| {
        writer.writeAll(lookOf(binding.held(index), false, family, words).word) catch return writer.buffered();
        writer.writeAll(" + ") catch return writer.buffered();
    }
    writer.writeAll(lookOfBinding(binding, family, words).word) catch return writer.buffered();
    return writer.buffered();
}

// ─── Controllers ───────────────────────────────────────────────────────────

/// What one maker prints on a button.
const Print = struct {
    word: []const u8,
    mark: Mark = .none,
    /// Its line in `strings.json` (`buttons.<key>`); empty for letters, which
    /// are the same in every language.
    key: []const u8 = "",
};

const PadButton = struct {
    name: []const u8,
    shape: Shape,
    xbox: Print,
    playstation: Print,
    nintendo: Print,
    deck: Print,

    fn on(self: *const PadButton, family: Family) Print {
        return switch (family) {
            .playstation => self.playstation,
            .nintendo => self.nintendo,
            .deck => self.deck,
            // A controller nobody knows has these letters more often than any.
            .xbox, .keyboard, .touch => self.xbox,
        };
    }
};

const up: Print = .{ .word = "D-pad up", .mark = .up, .key = "dpad_up" };
const down: Print = .{ .word = "D-pad down", .mark = .down, .key = "dpad_down" };
const left: Print = .{ .word = "D-pad left", .mark = .left, .key = "dpad_left" };
const right: Print = .{ .word = "D-pad right", .mark = .right, .key = "dpad_right" };
const view: Print = .{ .word = "View", .mark = .windows, .key = "view" };
const menu: Print = .{ .word = "Menu", .mark = .lines, .key = "menu" };
const pad: Print = .{ .word = "Touchpad", .key = "touchpad" };

const pad_buttons = [_]PadButton{
    .{ .name = "south", .shape = .face, .xbox = .{ .word = "A" }, .playstation = .{ .word = "Cross", .mark = .cross, .key = "cross" }, .nintendo = .{ .word = "B" }, .deck = .{ .word = "A" } },
    .{ .name = "east", .shape = .face, .xbox = .{ .word = "B" }, .playstation = .{ .word = "Circle", .mark = .circle, .key = "circle" }, .nintendo = .{ .word = "A" }, .deck = .{ .word = "B" } },
    .{ .name = "west", .shape = .face, .xbox = .{ .word = "X" }, .playstation = .{ .word = "Square", .mark = .square, .key = "square" }, .nintendo = .{ .word = "Y" }, .deck = .{ .word = "X" } },
    .{ .name = "north", .shape = .face, .xbox = .{ .word = "Y" }, .playstation = .{ .word = "Triangle", .mark = .triangle, .key = "triangle" }, .nintendo = .{ .word = "X" }, .deck = .{ .word = "Y" } },
    .{ .name = "back", .shape = .small, .xbox = view, .playstation = .{ .word = "Create", .mark = .share, .key = "create" }, .nintendo = .{ .word = "Minus", .mark = .minus, .key = "minus" }, .deck = view },
    .{ .name = "start", .shape = .small, .xbox = menu, .playstation = .{ .word = "Options", .mark = .lines, .key = "options" }, .nintendo = .{ .word = "Plus", .mark = .plus, .key = "plus" }, .deck = menu },
    .{ .name = "guide", .shape = .small, .xbox = .{ .word = "Home", .mark = .home, .key = "home" }, .playstation = .{ .word = "Home", .mark = .home, .key = "home" }, .nintendo = .{ .word = "Home", .mark = .home, .key = "home" }, .deck = .{ .word = "Home", .mark = .home, .key = "home" } },
    .{ .name = "leftstick", .shape = .click, .xbox = .{ .word = "LS" }, .playstation = .{ .word = "L3" }, .nintendo = .{ .word = "LS" }, .deck = .{ .word = "L3" } },
    .{ .name = "rightstick", .shape = .click, .xbox = .{ .word = "RS" }, .playstation = .{ .word = "R3" }, .nintendo = .{ .word = "RS" }, .deck = .{ .word = "R3" } },
    .{ .name = "leftshoulder", .shape = .shoulder, .xbox = .{ .word = "LB" }, .playstation = .{ .word = "L1" }, .nintendo = .{ .word = "L" }, .deck = .{ .word = "L1" } },
    .{ .name = "rightshoulder", .shape = .shoulder, .xbox = .{ .word = "RB" }, .playstation = .{ .word = "R1" }, .nintendo = .{ .word = "R" }, .deck = .{ .word = "R1" } },
    .{ .name = "lefttrigger", .shape = .trigger, .xbox = .{ .word = "LT" }, .playstation = .{ .word = "L2" }, .nintendo = .{ .word = "ZL" }, .deck = .{ .word = "L2" } },
    .{ .name = "righttrigger", .shape = .trigger, .xbox = .{ .word = "RT" }, .playstation = .{ .word = "R2" }, .nintendo = .{ .word = "ZR" }, .deck = .{ .word = "R2" } },
    .{ .name = "dpup", .shape = .dpad, .xbox = up, .playstation = up, .nintendo = up, .deck = up },
    .{ .name = "dpdown", .shape = .dpad, .xbox = down, .playstation = down, .nintendo = down, .deck = down },
    .{ .name = "dpleft", .shape = .dpad, .xbox = left, .playstation = left, .nintendo = left, .deck = left },
    .{ .name = "dpright", .shape = .dpad, .xbox = right, .playstation = right, .nintendo = right, .deck = right },
    .{ .name = "misc1", .shape = .shoulder, .xbox = .{ .word = "Share", .key = "share" }, .playstation = .{ .word = "Mute", .key = "mute" }, .nintendo = .{ .word = "Capture", .key = "capture" }, .deck = .{ .word = "Quick access", .key = "quick_access" } },
    .{ .name = "paddle1", .shape = .shoulder, .xbox = .{ .word = "P1" }, .playstation = .{ .word = "RB" }, .nintendo = .{ .word = "GR" }, .deck = .{ .word = "R4" } },
    .{ .name = "paddle2", .shape = .shoulder, .xbox = .{ .word = "P3" }, .playstation = .{ .word = "LB" }, .nintendo = .{ .word = "GL" }, .deck = .{ .word = "L4" } },
    .{ .name = "paddle3", .shape = .shoulder, .xbox = .{ .word = "P2" }, .playstation = .{ .word = "Fn R" }, .nintendo = .{ .word = "P2" }, .deck = .{ .word = "R5" } },
    .{ .name = "paddle4", .shape = .shoulder, .xbox = .{ .word = "P4" }, .playstation = .{ .word = "Fn L" }, .nintendo = .{ .word = "P4" }, .deck = .{ .word = "L5" } },
    .{ .name = "touchpad", .shape = .shoulder, .xbox = pad, .playstation = pad, .nintendo = pad, .deck = pad },
};

const sticks = [_]struct { name: []const u8, legend: []const u8, there: Mark, back: Mark, key: [2][]const u8, word: [2][]const u8 }{
    .{ .name = "leftx", .legend = "L", .there = .right, .back = .left, .key = .{ "left_stick_right", "left_stick_left" }, .word = .{ "Left stick right", "Left stick left" } },
    .{ .name = "lefty", .legend = "L", .there = .down, .back = .up, .key = .{ "left_stick_down", "left_stick_up" }, .word = .{ "Left stick down", "Left stick up" } },
    .{ .name = "rightx", .legend = "R", .there = .right, .back = .left, .key = .{ "right_stick_right", "right_stick_left" }, .word = .{ "Right stick right", "Right stick left" } },
    .{ .name = "righty", .legend = "R", .there = .down, .back = .up, .key = .{ "right_stick_down", "right_stick_up" }, .word = .{ "Right stick down", "Right stick up" } },
};

/// A stick pushed one way.
fn stickLook(name: []const u8, negative: bool, words: Words) ?Look {
    for (&sticks) |*stick| {
        if (!std.ascii.eqlIgnoreCase(stick.name, name)) continue;
        const way: usize = if (negative) 1 else 0;
        return .{
            .shape = .stick,
            .mark = if (negative) stick.back else stick.there,
            .legend = stick.legend,
            .word = words.sayOf("buttons.", stick.key[way], "", stick.word[way]),
        };
    }
    return null;
}

/// A whole stick, for an action that is pushed every way: `Left stick`.
pub fn wholeStick(name: []const u8, words: Words) ?Look {
    if (std.ascii.eqlIgnoreCase(name, "leftx") or std.ascii.eqlIgnoreCase(name, "lefty"))
        return .{ .shape = .stick, .legend = "L", .word = words.say("buttons.left_stick", "Left stick") };
    if (std.ascii.eqlIgnoreCase(name, "rightx") or std.ascii.eqlIgnoreCase(name, "righty"))
        return .{ .shape = .stick, .legend = "R", .word = words.say("buttons.right_stick", "Right stick") };
    if (std.ascii.eqlIgnoreCase(name, "MouseDX") or std.ascii.eqlIgnoreCase(name, "MouseDY"))
        return .{ .shape = .mouse, .word = words.say("buttons.mouse", "Mouse") };
    if (std.ascii.eqlIgnoreCase(name, "MouseWheel"))
        return .{ .shape = .mouse, .mark = .wheel, .word = words.say("buttons.wheel", "Mouse wheel") };
    return if (action_shape.isMotion(name)) tilt(words) else null;
}

/// The controller turned in the hands: no button at all, so the word is what
/// is drawn.
fn tilt(words: Words) Look {
    const said = words.say("buttons.tilt", "Tilt");
    return .{ .shape = .shoulder, .legend = said, .word = said };
}

/// The stick drawn on the glass, which is neither the left one nor the right:
/// `Stick`, or pushed one way, `Stick up`.
pub fn glassStick(way: Mark, words: Words) Look {
    const said: [2][]const u8 = switch (way) {
        .up => .{ "stick_up", "Stick up" },
        .down => .{ "stick_down", "Stick down" },
        .left => .{ "stick_left", "Stick left" },
        .right => .{ "stick_right", "Stick right" },
        else => return .{ .shape = .stick, .word = words.say("buttons.stick", "Stick") },
    };
    return .{ .shape = .stick, .mark = way, .word = words.sayOf("buttons.", said[0], "", said[1]) };
}

/// **The words for a picture** read back out of a line (`ui/button_run.zig`),
/// which has its shape, its sign and its letters but not its name.
pub fn wordOf(shape: Shape, mark: Mark, legend: []const u8, words: Words) []const u8 {
    switch (shape) {
        .stick => {
            if (legend.len == 0) return glassStick(mark, words).word;
            for (&sticks) |*stick| {
                if (!std.mem.eql(u8, stick.legend, legend)) continue;
                if (mark == .none) return if (wholeStick(stick.name, words)) |look| look.word else legend;
                if (mark == stick.there or mark == stick.back) return if (stickLook(stick.name, mark == stick.back, words)) |look| look.word else legend;
            }
        },
        .mouse => if (mark == .none or mark == .wheel) {
            if (wholeStick(if (mark == .none) "MouseDX" else "MouseWheel", words)) |look| return look.word;
        } else for (&mouse_buttons) |*button| {
            const back = mark == .wheel_down and button.mark == .wheel_up;
            if (button.mark == mark or back) return lookOf(button.name, back, .keyboard, words).word;
        },
        .key => if (mark != .none) {
            for (&keys) |*key| if (key.mark == mark) return words.sayOf("buttons.", key.key, "", key.word);
        },
        .touch => {},
        .arrow => return switch (mark) {
            .left => "left",
            .right => "right",
            .up => "up",
            else => "behind",
        },
        else => for (&pad_buttons) |*button| {
            if (button.shape != shape) continue;
            for ([_]Family{ .xbox, .playstation, .nintendo, .deck }) |family| {
                const print = button.on(family);
                if (print.mark != mark) continue;
                // Two makers have the same three lines on a button and call it
                // by two names.
                if ((mark == .none or shape == .small) and !std.mem.eql(u8, print.word, legend)) continue;
                return lookOf(button.name, false, family, words).word;
            }
        },
    }
    return legend;
}

// ─── The mouse and the keyboard ────────────────────────────────────────────

const mouse_buttons = [_]struct { name: []const u8, mark: Mark, key: []const u8, word: []const u8 }{
    .{ .name = "Mouse1", .mark = .left_button, .key = "left_click", .word = "Left click" },
    .{ .name = "Mouse2", .mark = .right_button, .key = "right_click", .word = "Right click" },
    .{ .name = "Mouse3", .mark = .middle_button, .key = "middle_click", .word = "Middle click" },
    .{ .name = "MouseWheel", .mark = .wheel_up, .key = "wheel_up", .word = "Wheel up" },
};

/// Keys whose name in the map is not what is printed on them. The rest say
/// their own name, which is already what the player's layout prints there
/// (`runtime/sdl_keys.zig`).
const keys = [_]struct { name: []const u8, key: []const u8, word: []const u8, mark: Mark = .none }{
    .{ .name = "Return", .key = "enter", .word = "Enter" },
    .{ .name = "Escape", .key = "escape", .word = "Esc" },
    .{ .name = "Space", .key = "space", .word = "Space" },
    .{ .name = "Tab", .key = "tab", .word = "Tab" },
    .{ .name = "Backspace", .key = "backspace", .word = "Backspace" },
    .{ .name = "Delete", .key = "delete", .word = "Delete" },
    .{ .name = "Insert", .key = "insert", .word = "Insert" },
    .{ .name = "Home", .key = "home_key", .word = "Home" },
    .{ .name = "End", .key = "end_key", .word = "End" },
    .{ .name = "PageUp", .key = "page_up", .word = "Page Up" },
    .{ .name = "PageDown", .key = "page_down", .word = "Page Down" },
    .{ .name = "CapsLock", .key = "caps_lock", .word = "Caps Lock" },
    .{ .name = "Left Ctrl", .key = "ctrl", .word = "Ctrl" },
    .{ .name = "Left Shift", .key = "shift", .word = "Shift" },
    .{ .name = "Left Alt", .key = "alt", .word = "Alt" },
    .{ .name = "Right Ctrl", .key = "right_ctrl", .word = "Right Ctrl" },
    .{ .name = "Right Shift", .key = "right_shift", .word = "Right Shift" },
    .{ .name = "Right Alt", .key = "right_alt", .word = "Right Alt" },
    .{ .name = "Up", .key = "up", .word = "Up arrow", .mark = .up },
    .{ .name = "Down", .key = "down", .word = "Down arrow", .mark = .down },
    .{ .name = "Left", .key = "left", .word = "Left arrow", .mark = .left },
    .{ .name = "Right", .key = "right", .word = "Right arrow", .mark = .right },
    .{ .name = "Keypad Enter", .key = "num_enter", .word = "Num Enter" },
    .{ .name = "Keypad +", .key = "num_plus", .word = "Num +" },
    .{ .name = "Keypad -", .key = "num_minus", .word = "Num -" },
    .{ .name = "Keypad *", .key = "num_times", .word = "Num *" },
    .{ .name = "Keypad /", .key = "num_divide", .word = "Num /" },
    .{ .name = "Keypad .", .key = "num_dot", .word = "Num ." },
    .{ .name = "Keypad 0", .key = "num_0", .word = "Num 0" },
    .{ .name = "Keypad 1", .key = "num_1", .word = "Num 1" },
    .{ .name = "Keypad 2", .key = "num_2", .word = "Num 2" },
    .{ .name = "Keypad 3", .key = "num_3", .word = "Num 3" },
    .{ .name = "Keypad 4", .key = "num_4", .word = "Num 4" },
    .{ .name = "Keypad 5", .key = "num_5", .word = "Num 5" },
    .{ .name = "Keypad 6", .key = "num_6", .word = "Num 6" },
    .{ .name = "Keypad 7", .key = "num_7", .word = "Num 7" },
    .{ .name = "Keypad 8", .key = "num_8", .word = "Num 8" },
    .{ .name = "Keypad 9", .key = "num_9", .word = "Num 9" },
};

test {
    _ = @import("button_names_tests.zig");
}
