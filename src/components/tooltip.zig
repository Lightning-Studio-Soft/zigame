//! **Tooltip** — what a widget says of itself when it is pointed at, or has the focus
//! for a while (docs/UI.md -> "Tooltips").
//!
//! ```json
//! "Tooltip": { "text": "[b]{item.name}[/b]\nWeighs {item.weight}" }
//! "Tooltip": { "template": "ItemTip", "compare": "worn", "compare_where": "slot = {item.slot}" }
//! ```
//!
//! It goes on the widget itself: a button, a picture, a `List` for all of its rows, a
//! rich `Text` for its links. It says a line, or it is a panel of the same screen, laid
//! out with the row it is about; beside it stands the one it is compared with. It comes
//! by itself and nothing in it is pressed, until somebody pins it.
const component_meta = @import("../ecs/component_meta.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Which side of its widget it stands on.
pub const Side = enum(u8) {
    /// Where there is room: to the right, to the left, below, above.
    auto = 0,
    right = 1,
    left = 2,
    below = 3,
    above = 4,
    /// Beside the pointer, and with it; of what has the focus, as `auto`.
    pointer = 5,
};

/// Longest line that asks for a row.
pub const max_where_len: usize = 127;
pub const WhereText = [max_where_len + 1]u8;

pub const Tooltip = struct {
    /// What it says, with the marks of a rich text.
    text: [ui_common.max_text_len + 1]u8 = @splat(0),
    text_len: u8 = 0,
    /// A panel of the same screen to show instead, by its name.
    template: ui_common.SourceText = @splat(0),
    template_len: u8 = 0,
    /// The table with the row it is about, and which row of it. Empty is the row its
    /// widget is in.
    items: ui_common.SourceText = @splat(0),
    items_len: u8 = 0,
    where: WhereText = @splat(0),
    where_len: u8 = 0,
    /// The table with the row to compare it with, and which row of it.
    compare: ui_common.SourceText = @splat(0),
    compare_len: u8 = 0,
    compare_where: WhereText = @splat(0),
    compare_where_len: u8 = 0,
    /// Said over the one it is compared with.
    compare_title: ui_common.SourceText = @splat(0),
    compare_title_len: u8 = 0,
    /// Seconds before it comes; right after another one it comes at once.
    delay: f32 = 0.4,
    side: Side = .auto,
    /// The widest its words get, in pixels at 1080p; a template is as wide as it says.
    width: f32 = 420,
    /// Whether it can be pinned.
    pin: bool = true,
    /// The theme's style for its box and its words. Empty takes the one named `tooltip`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,

    pub fn getText(self: *const Tooltip) []const u8 {
        return self.text[0..self.text_len];
    }

    pub fn setText(self: *Tooltip, line: []const u8) void {
        ui_common.setString(&self.text, &self.text_len, line);
    }

    pub fn getTemplate(self: *const Tooltip) []const u8 {
        return self.template[0..self.template_len];
    }

    pub fn setTemplate(self: *Tooltip, name: []const u8) void {
        ui_common.setString(&self.template, &self.template_len, name);
    }

    pub fn getItems(self: *const Tooltip) []const u8 {
        return self.items[0..self.items_len];
    }

    pub fn getWhere(self: *const Tooltip) []const u8 {
        return self.where[0..self.where_len];
    }

    pub fn getCompare(self: *const Tooltip) []const u8 {
        return self.compare[0..self.compare_len];
    }

    pub fn getCompareWhere(self: *const Tooltip) []const u8 {
        return self.compare_where[0..self.compare_where_len];
    }

    pub fn getCompareTitle(self: *const Tooltip) []const u8 {
        return self.compare_title[0..self.compare_title_len];
    }

    pub fn getStyle(self: *const Tooltip) []const u8 {
        return if (self.style_len == 0) "tooltip" else self.style[0..self.style_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "text", .display_name = "Text", .field_type = .string, .len_field = "text_len", .tooltip = "What it says, with the marks of a rich Text: [b]{item.name}[/b]. {name} shows a value, @key a line from strings.json." },
    .{ .name = "template", .display_name = "Template", .field_type = .string, .len_field = "template_len", .tooltip = "A Panel of the same screen to show instead of text, by its name; set its visible to false. What is in it shows the row it is about: {item.damage}, and {other.damage} of the one it is compared with." },
    .{ .name = "items", .display_name = "Items", .field_type = .string, .len_field = "items_len", .tooltip = "The table with the row it is about, named as List.items names one. Empty is the row its widget is in." },
    .{ .name = "where", .display_name = "Where", .field_type = .string, .len_field = "where_len", .tooltip = "Which row of items: id = {item.item}; for the links of a rich Text id = {link}." },
    .{ .name = "compare", .display_name = "Compare", .field_type = .string, .len_field = "compare_len", .tooltip = "The table with the row to show beside it, such as what the player wears. In the template {item.damage - other.damage:+} says how much better it is." },
    .{ .name = "compare_where", .display_name = "Compare where", .field_type = .string, .len_field = "compare_where_len", .tooltip = "Which row of compare: slot = {item.slot}. No such row, and nothing stands beside it." },
    .{ .name = "compare_title", .display_name = "Compare title", .field_type = .string, .len_field = "compare_title_len", .tooltip = "Said over the one it is compared with, such as Worn; @key looks it up in strings.json." },
    .{ .name = "delay", .display_name = "Delay", .field_type = .float, .min = 0, .max = 10, .speed = 0.05, .tooltip = "Seconds before it comes. Right after another one it comes at once." },
    .{ .name = "side", .display_name = "Side", .field_type = .enum_field, .tooltip = "auto (where there is room), right, left, below, above or pointer (beside the pointer, and with it)." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 40, .max = 1600, .speed = 1, .tooltip = "The widest its words get, in pixels at 1080p. A template is as wide as it says." },
    .{ .name = "pin", .display_name = "Pin", .field_type = .bool, .tooltip = "It can be pinned: it stays, its links can be pressed, and the next one stands beside it. Back takes it down." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for its box and its words. Empty takes the one named tooltip." },
};

pub const meta = component_meta.describe(Tooltip, .{
    .name = "Tooltip",
    .category = "UI",
    .description = "On a widget: what it says of itself when it is pointed at or has the focus for a while. A line, or a panel of the screen for the row it is about, with what it is compared with beside it.",
    .also = "hover hint help info popup",
}, &fields);

test {
    _ = @import("tooltip_tests.zig");
}
