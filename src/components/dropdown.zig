//! **Dropdown** — one of many in the room of one: a resolution, a language, a class
//! (docs/UI.md -> "Values").
//!
//! ```json
//! "Dropdown": { "bind": "class", "options": [ { "label": "Mage", "value": "mage" }, { "label": "Archer", "value": "archer" } ] }
//! ```
//!
//! What there is to choose is written in `options`, or is a table as a `List` shows one
//! (`items`). Pressed, it opens a list over everything else on the screen; the arrows or
//! the pad walk it, accept takes one, back leaves things as they were.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// The most options written in the file; a table has as many as it likes.
pub const max_options: usize = 32;

/// One thing to choose.
pub const Option = struct {
    label: ui_common.SourceText = @splat(0),
    label_len: u8 = 0,
    /// What it stands for; empty is its label.
    value: ui_common.SourceText = @splat(0),
    value_len: u8 = 0,

    pub fn getLabel(self: *const Option) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn getValue(self: *const Option) []const u8 {
        return if (self.value_len != 0) self.value[0..self.value_len] else self.getLabel();
    }

    pub fn of(label: []const u8, value: []const u8) Option {
        var out: Option = .{};
        ui_common.setString(&out.label, &out.label_len, label);
        ui_common.setString(&out.value, &out.value_len, value);
        return out;
    }
};

pub const Dropdown = struct {
    options: [max_options]Option = @splat(.{}),
    option_count: u8 = 0,
    /// A table instead of `options`, named as `List.items` names one.
    items: ui_common.SourceText = @splat(0),
    items_len: u8 = 0,
    /// The line each of its rows shows, and the value it stands for.
    item_label: ui_common.SourceText = component_meta.fixedString(ui_common.max_source_len + 1, "{item.name}"),
    item_label_len: u8 = "{item.name}".len,
    item_value: ui_common.SourceText = component_meta.fixedString(ui_common.max_source_len + 1, "{item.id}"),
    item_value_len: u8 = "{item.id}".len,
    /// What it changes (`ui_common.bind_field`).
    bind: ui_common.SourceText = @splat(0),
    bind_len: u8 = 0,
    /// What is chosen until somebody chooses.
    value: ui_common.SourceText = @splat(0),
    value_len: u8 = 0,
    /// Said while nothing is chosen.
    placeholder: ui_common.SourceText = @splat(0),
    placeholder_len: u8 = 0,
    /// How many are seen at once; the rest scrolls.
    shown: i32 = 8,
    /// Off greys it out: it can be read, not opened.
    enabled: bool = true,
    /// The theme's style for it closed. Empty takes the one named `dropdown`.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    /// Text height in pixels at 1080p; 0 takes the style's, else the theme's medium
    /// size.
    text_size: f32 = 0,
    /// What happens on `change` and `focus`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 320, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getOptions(self: *const Dropdown) []const Option {
        return self.options[0..@min(self.option_count, max_options)];
    }

    /// One more to choose. False when there is no room.
    pub fn add(self: *Dropdown, option: Option) bool {
        if (self.option_count >= max_options) return false;
        self.options[self.option_count] = option;
        self.option_count += 1;
        return true;
    }

    pub fn getItems(self: *const Dropdown) []const u8 {
        return self.items[0..self.items_len];
    }

    pub fn setItems(self: *Dropdown, name: []const u8) void {
        ui_common.setString(&self.items, &self.items_len, name);
    }

    pub fn getItemLabel(self: *const Dropdown) []const u8 {
        return self.item_label[0..self.item_label_len];
    }

    pub fn getItemValue(self: *const Dropdown) []const u8 {
        return self.item_value[0..self.item_value_len];
    }

    pub fn getBind(self: *const Dropdown) []const u8 {
        return self.bind[0..self.bind_len];
    }

    pub fn setBind(self: *Dropdown, name: []const u8) void {
        ui_common.setString(&self.bind, &self.bind_len, name);
    }

    pub fn getValue(self: *const Dropdown) []const u8 {
        return self.value[0..self.value_len];
    }

    pub fn getPlaceholder(self: *const Dropdown) []const u8 {
        return self.placeholder[0..self.placeholder_len];
    }

    pub fn getStyle(self: *const Dropdown) []const u8 {
        return self.style[0..self.style_len];
    }
};

const option_fields = [_]FieldDescriptor{
    .{ .name = "label", .display_name = "Label", .field_type = .string, .len_field = "label_len", .tooltip = "Its words; @key looks them up in strings.json, {name} shows a value." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "What it stands for (mage). Empty is its label." },
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "items", .display_name = "Items", .field_type = .string, .len_field = "items_len", .tooltip = "A table to choose from instead of options, named as List.items names one: what zigame.ui.set_items gives, or data/classes.json." },
    .{ .name = "item_label", .display_name = "Item label", .field_type = .string, .len_field = "item_label_len", .tooltip = "The line each row of the table shows: {item.name}." },
    .{ .name = "item_value", .display_name = "Item value", .field_type = .string, .len_field = "item_value_len", .tooltip = "What a row of the table stands for: {item.id}." },
    ui_common.bind_field,
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "What is chosen until somebody chooses, when what it is bound to says nothing yet." },
    .{ .name = "placeholder", .display_name = "Placeholder", .field_type = .string, .len_field = "placeholder_len", .tooltip = "Said in a quiet colour while nothing is chosen; @key looks it up in strings.json." },
    .{ .name = "shown", .display_name = "Shown", .field_type = .int, .min = 1, .max = 64, .tooltip = "How many are seen at once when it is open; the rest scrolls." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off greys it out: it can be read, not opened." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for it closed. Empty takes the one named dropdown. The open list takes <style>_menu, else menu, and each line of it <style>_option, else option." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the style's, else the theme's medium size." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{
    .{
        .name = "options",
        .display_name = "Options",
        .row_name = "Option",
        .count_field = "option_count",
        .fields = &option_fields,
        .tooltip = "What there is to choose, in its order.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(Dropdown, .{
    .name = "Dropdown",
    .category = "UI",
    .description = "One of many in the room of one: a resolution, a language, a class. Pressed, it opens a list over everything else on the screen. bind says what it sets; {Name.value} is what is chosen and {Name.label} its words. It emits change.",
    .also = "select combo box choose picker",
}, &fields, &rows);

test {
    _ = @import("ui_values_tests.zig");
}
