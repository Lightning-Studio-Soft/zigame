//! **Motion** — how a widget moves (docs/UI.md -> "Movement"): it comes in and goes, it
//! answers the pointer, and it says that what it shows has changed. Beside any widget, a
//! row for each movement:
//!
//! ```json
//! "Motion": { "moves": [
//!   { "on": "show", "kind": "slide", "by": [0, 40] },
//!   { "on": "hide", "kind": "fade" },
//!   { "on": "fall", "of": "{health}", "kind": "shake" } ] }
//! ```
//!
//! It is only how the widget is drawn. Where it is pressed, what the checks measure and
//! what a recording holds is where it stands at rest.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const show_when = @import("show_when.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// What begins a movement.
pub const On = enum(u8) {
    /// It comes into sight: its screen is shown, its page is turned to, what its
    /// `ShowWhen` waits for is so; a row that is new in its list.
    show = 0,
    /// It goes. It is drawn until this is over, and pressed no more.
    hide = 1,
    /// What it shows, or what `of` names, is another than it was.
    change = 2,
    /// The number of it is more, and less.
    rise = 3,
    fall = 4,
    /// While the pointer is on it, while it has the focus, while it is held down: it goes
    /// there and stays, and comes back after.
    hover = 5,
    focus = 6,
    press = 7,
    /// Again and again, as long as it is there.
    always = 8,
    /// When a script says so: `zigame.ui.play("Title")`.
    call = 9,

    /// Whether it lasts as long as a hand is there.
    pub fn isHeld(self: On) bool {
        return self == .hover or self == .focus or self == .press;
    }
};

/// What it does.
pub const Kind = enum(u8) {
    /// Seen little by little, from `amount` of it (nothing).
    fade = 0,
    /// From `by` pixels away.
    slide = 1,
    /// From `amount` times its size.
    grow = 2,
    /// Up to `amount` times its size, and back.
    pulse = 3,
    /// Down to `amount` of it to be seen, and back.
    blink = 4,
    /// By `by` pixels one way and the other, less and less.
    shake = 5,
    /// The numbers it shows run from what they were to what they are.
    count = 6,

    /// Whether it ends where it began.
    pub fn comesBack(self: Kind) bool {
        return self == .pulse or self == .blink or self == .shake;
    }
};

/// How it goes there.
pub const Ease = enum(u8) {
    /// Fast, then slower: what comes to rest.
    out = 0,
    /// Slowly at first: what leaves.
    in = 1,
    in_out = 2,
    linear = 3,
    /// A little too far, and back.
    back = 4,
};

/// The most movements one widget has.
pub const max_moves: usize = 6;

/// One movement.
pub const Move = struct {
    on: On = .show,
    kind: Kind = .fade,
    /// How much: of it seen (`fade`, `blink`), times its size (`grow`, `pulse`), or what a
    /// `count` begins at when it is shown. −1 is the kind's own.
    amount: f32 = -1,
    /// How far away, right and down in pixels at 1080p (`slide`, `shake`); 0 and 0 is the
    /// kind's own.
    by: math.Vec = .{ 0, 0, 0, 0 },
    seconds: f32 = 0.25,
    /// How long before it begins.
    delay: f32 = 0,
    /// More than 0: not the widget but what is in it, a list's rows or a panel's children,
    /// one after the other and each this much later.
    each: f32 = 0,
    ease: Ease = .out,
    /// Only while this is so, as a `ShowWhen` says it.
    when: [show_when.max_when_len + 1]u8 = @splat(0),
    when_len: u8 = 0,
    /// What `change`, `rise` and `fall` watch: `{health}`. Empty is what the widget shows.
    of: ui_common.SourceText = @splat(0),
    of_len: u8 = 0,

    pub fn getWhen(self: *const Move) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn getOf(self: *const Move) []const u8 {
        return self.of[0..self.of_len];
    }

    pub fn setWhen(self: *Move, line: []const u8) void {
        ui_common.setString(&self.when, &self.when_len, line);
    }

    pub fn setOf(self: *Move, line: []const u8) void {
        ui_common.setString(&self.of, &self.of_len, line);
    }

    /// How much, as the kind has it when nothing was said.
    pub fn amountOf(self: *const Move) f32 {
        if (self.amount >= 0) return self.amount;
        return switch (self.kind) {
            .fade, .count => 0,
            .grow => 0.85,
            .pulse => 1.15,
            .blink => 0.35,
            .slide, .shake => 1,
        };
    }

    pub fn byOf(self: *const Move) [2]f32 {
        if (self.by[0] != 0 or self.by[1] != 0) return .{ self.by[0], self.by[1] };
        return if (self.kind == .shake) .{ 8, 0 } else .{ 0, 40 };
    }
};

pub const Motion = struct {
    moves: [max_moves]Move = @splat(.{}),
    move_count: u8 = 0,

    pub fn getMoves(self: *const Motion) []const Move {
        return self.moves[0..@min(self.move_count, max_moves)];
    }

    /// Add one. False when it has as many as it holds.
    pub fn add(self: *Motion, move: Move) bool {
        if (self.move_count >= max_moves) return false;
        self.moves[self.move_count] = move;
        self.move_count += 1;
        return true;
    }

    pub fn has(self: *const Motion, on: On) bool {
        for (self.getMoves()) |*move| if (move.on == on) return true;
        return false;
    }
};

const move_fields = [_]FieldDescriptor{
    .{ .name = "on", .display_name = "On", .field_type = .enum_field, .tooltip = "What begins it: show and hide (it comes into sight, it goes), change, rise and fall (what it shows, or what of names), hover, focus and press (as long as that lasts), always, or call (zigame.ui.play)." },
    .{ .name = "kind", .display_name = "Kind", .field_type = .enum_field, .tooltip = "fade, slide (from by pixels away), grow (from amount times its size), pulse (bigger and back), blink (fainter and back), shake, or count (its numbers run up or down to what they are)." },
    .{ .name = "amount", .display_name = "Amount", .field_type = .float, .min = -1, .max = 100, .speed = 0.05, .tooltip = "How much of it is seen (fade, blink), how many times its size (grow, pulse), or the number a count begins at when it is shown; -1 is the kind's own." },
    .{ .name = "by", .display_name = "By", .field_type = .vec2, .speed = 1.0, .tooltip = "How far away a slide begins and a shake goes: right and down, in pixels at 1080p. 0, 0 is the kind's own." },
    .{ .name = "seconds", .display_name = "Seconds", .field_type = .float, .min = 0, .max = 60, .speed = 0.05, .tooltip = "How long it takes; one that is always there takes this long for each time." },
    .{ .name = "delay", .display_name = "Delay", .field_type = .float, .min = 0, .max = 60, .speed = 0.05, .tooltip = "How long before it begins, in seconds." },
    .{ .name = "each", .display_name = "Each", .field_type = .float, .min = 0, .max = 10, .speed = 0.01, .tooltip = "More than 0: a list's rows or a panel's children move instead, one after the other, each this many seconds later." },
    .{ .name = "ease", .display_name = "Ease", .field_type = .enum_field, .tooltip = "out (fast, then slower), in, in_out, linear, or back (a little too far, and back)." },
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "Only while this is so: {health} < 25. Written as a ShowWhen's." },
    .{ .name = "of", .display_name = "Of", .field_type = .string, .len_field = "of_len", .tooltip = "What change, rise and fall watch: {health}. Empty is what the widget itself shows." },
};

pub const fields = [_]FieldDescriptor{};

pub const rows = [_]RowsDescriptor{.{
    .name = "moves",
    .display_name = "Moves",
    .row_name = "Move",
    .count_field = "move_count",
    .fields = &move_fields,
    .tooltip = "Its movements; several at once add up.",
}};

pub const meta = component_meta.describeWithRows(Motion, .{
    .name = "Motion",
    .category = "UI",
    .description = "Beside a panel or any other widget: how it moves. It fades, slides or grows in when its screen opens and out when that goes, its numbers count up, it pulses, blinks or shakes when what it shows changes, and it answers the pointer and the focus. Only how it is drawn: it is pressed where it stands.",
    .also = "animation animate transition tween",
}, &fields, &rows);

test {
    _ = @import("motion_tests.zig");
}
