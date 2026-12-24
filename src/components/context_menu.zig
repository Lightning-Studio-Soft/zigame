//! **ContextMenu** — what can be done with a thing, asked for with the pointer's right
//! button, the menu key or a pad (docs/UI.md -> "Menus and questions").
//!
//! ```json
//! "ContextMenu": { "options": [
//!     { "label": "Wear", "value": "wear", "when": "{item.slot}" },
//!     { "label": "Sell for {item.price}", "value": "sell" },
//!     { "label": "Destroy", "value": "destroy" } ],
//!   "reactions": [ { "on": "menu", "event": "destroy", "do": "ask", "value": "Destroy {item.name}?" } ] }
//! ```
//!
//! It goes on the widget itself or on what that stands in: on a `List` it is the menu of
//! each of its rows, on a panel of everything in it. What is taken is the event `menu`
//! with the option's value as its name, heard by the rows beside it, then by those of
//! what it stands in, up to the screen's.
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");
const show_when = @import("show_when.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Effect = show_when.Effect;

/// The most lines a menu has.
pub const max_options: usize = 24;

/// One thing that can be done.
pub const Option = struct {
    label: ui_common.SourceText = @splat(0),
    label_len: u8 = 0,
    /// What it is called in the event; empty is its label.
    value: ui_common.SourceText = @splat(0),
    value_len: u8 = 0,
    /// A picture before its words.
    icon: ui_common.SourceText = @splat(0),
    icon_len: u8 = 0,
    /// What must be so, as `ShowWhen` says it, and what follows from it.
    when: [show_when.max_when_len + 1]u8 = @splat(0),
    when_len: u8 = 0,
    effect: Effect = .show,

    pub fn getLabel(self: *const Option) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn getValue(self: *const Option) []const u8 {
        return if (self.value_len != 0) self.value[0..self.value_len] else self.getLabel();
    }

    pub fn getIcon(self: *const Option) []const u8 {
        return self.icon[0..self.icon_len];
    }

    pub fn getWhen(self: *const Option) []const u8 {
        return self.when[0..self.when_len];
    }

    pub fn of(label: []const u8, value: []const u8, when: []const u8) Option {
        var out: Option = .{};
        ui_common.setString(&out.label, &out.label_len, label);
        ui_common.setString(&out.value, &out.value_len, value);
        ui_common.setString(&out.when, &out.when_len, when);
        return out;
    }
};

pub const ContextMenu = struct {
    options: [max_options]Option = @splat(.{}),
    option_count: u8 = 0,
    /// Said over the lines: what the menu is of.
    title: ui_common.SourceText = @splat(0),
    title_len: u8 = 0,
    /// The least it is wide, in pixels at 1080p; longer words make it wider.
    width: f32 = 200,
    /// The theme's style for its box. Empty takes the one named `menu`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the style's, else the theme's medium
    /// size.
    text_size: f32 = 0,
    /// What happens on `menu`, and on the `yes` and `no` of what a row asks.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn getOptions(self: *const ContextMenu) []const Option {
        return self.options[0..@min(self.option_count, max_options)];
    }

    /// One more line. False when there is no room.
    pub fn add(self: *ContextMenu, option: Option) bool {
        if (self.option_count >= max_options) return false;
        self.options[self.option_count] = option;
        self.option_count += 1;
        return true;
    }

    pub fn getTitle(self: *const ContextMenu) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn setTitle(self: *ContextMenu, line: []const u8) void {
        ui_common.setString(&self.title, &self.title_len, line);
    }

    pub fn getStyle(self: *const ContextMenu) []const u8 {
        return self.style[0..self.style_len];
    }
};

const option_fields = [_]FieldDescriptor{
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "Its words; {item.price} shows a value of the row it is about, @key a line from strings.json." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "What it is called in the menu event (sell), 31 letters at most there. Empty is its label." },
    .{ .name = "icon", .display_name = "Icon", .field_type = .string, .len_field = "icon_len", .tooltip = "A picture before its words, a project-relative path." },
    .{ .name = "when", .display_name = "When", .field_type = .string, .len_field = "when_len", .tooltip = "What must be so, as ShowWhen says it: {item.count} > 1. Empty is always." },
    .{ .name = "effect", .display_name = "Effect", .field_type = .enum_field, .tooltip = "What follows from when: show (the line is there only then), enable (it is grey otherwise) or select (it has a tick then)." },
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "title", .display_name = "Title", .field_type = .string, .len_field = "title_len", .tooltip = "Said over the lines, such as {item.name}; @key looks it up in strings.json. Empty has none." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 40, .max = 1600, .speed = 1, .tooltip = "The least it is wide, in pixels at 1080p; longer words make it wider." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for its box. Empty takes the one named menu. Its lines take <style>_option, else option, and its title <style>_title, else menu_title." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "options",
        .display_name = "Options",
        .row_name = "Option",
        .count_field = "option_count",
        .fields = &option_fields,
        .tooltip = "What can be done, in its order.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(ContextMenu, .{
    .name = "ContextMenu",
    .category = "UI",
    .description = "What can be done with a widget, with each row of a List or with anything in a Panel: a right click, the menu key or a pad's north opens it. What is taken is the event menu with the option's value as its name: {\"on\":\"menu\",\"event\":\"sell\"}, and ui_menu in a script.",
    .also = "popup actions options",
}, &fields, &rows);

test {
    _ = @import("context_menu_tests.zig");
}
