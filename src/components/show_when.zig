//! **ShowWhen** — a widget that is there, can be used, or looks chosen only while
//! something is so (docs/UI.md -> "Shown when").
//!
//! ```
//! { "when": "{item.count} > 1" }                       the count on a stack of things
//! { "when": "{gold} >= 250", "effect": "enable" }      a button to buy something
//! { "when": "{tab} = map", "effect": "select" }        the open one of three buttons
//! ```
//!
//! It goes on the widget itself, beside its `Text` or `Button`. The line is a
//! list filter's (`src/ui/conditions.zig`), so what a game's own numbers say
//! decides what a screen shows with no script watching them.
const component_meta = @import("../ecs/component_meta.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// What holds back while the line does not hold.
pub const Effect = enum(u8) {
    /// The widget and everything under it: not drawn, and no room kept for it.
    show = 0,
    /// Drawn greyed, and not to be pressed.
    enable = 1,
    /// Its style's `selected` look, which it has while the line holds.
    select = 2,
};

/// Longest line.
pub const max_when_len: usize = 127;

pub const ShowWhen = struct {
    /// What must be so: `{item.count} > 1; {locked} = false`. Empty always is.
    when: [max_when_len + 1]u8 = @splat(0),
    when_len: u8 = 0,
    effect: Effect = .show,

    pub fn getWhen(self: *const ShowWhen) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn setWhen(self: *ShowWhen, text: []const u8) void {
        ui_common.setString(&self.when, &self.when_len, text);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "What must be so: {item.count} > 1; {gold} >= 250. Several go between ; and all must hold. A value on its own asks whether it is something." },
    .{ .name = "effect", .display_name = "Effect", .field_type = .enum_field, .tooltip = "show (the widget is there only then), enable (it can be used only then) or select (it looks chosen then)." },
};

pub const meta = component_meta.describe(ShowWhen, .{
    .name = "ShowWhen",
    .category = "UI",
    .description = "On a widget: it is there, can be used or looks chosen only while something is so, from the game's variables or a list row's values.",
    .also = "hide visible condition enable disable if",
}, &fields);
