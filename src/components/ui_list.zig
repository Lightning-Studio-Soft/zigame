//! **List** — many things of one kind on a screen: a bag, an auction house, a
//! chat, a leaderboard (docs/UI.md -> "Lists").
//!
//! The first widget under a list is its **template**: it is drawn once for every
//! row of the table `items` names, with the row's own values in place of
//! `{item.name}`. Nothing else is made for a row, no entity and no component, so
//! five thousand rows cost what the twenty in sight cost.
//!
//! `items` names a table of the game's:
//!
//! ```
//! "bag"                      set by a script: zigame.ui.set_items("bag", rows)
//! "data/gear.json#weapons"   a file of the project
//! "Player/Inventory.items"   a component's rows; "*/Health" is every entity with one
//! ```
//!
//! It is a list, a grid of cells or a table with a header; it scrolls by itself
//! when it is taller than its box, filters and sorts, and keeps what is chosen by
//! the row, not by its place.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// How a list's rows are laid out.
pub const Layout = enum(u8) {
    /// One under the other.
    list = 0,
    /// Cells side by side, then the next line of them.
    grid = 1,
    /// One under the other, below a header with a cell for every column.
    table = 2,
};

/// What pressing a row does.
pub const Select = enum(u8) {
    /// Nobody chooses one: what is in the row is pressed, or the row itself when the list has a
    /// reaction to `activate`.
    none = 0,
    /// The row becomes the chosen one.
    one = 1,
    /// Each press chooses a row more, or lets it go.
    many = 2,
    /// The row with the focus is always the chosen one: a list beside a panel
    /// that says more about it.
    focused = 3,
};

/// Longest sort (`-price, name`) and column value (`{item.price:,} gold`).
pub const max_value_len: usize = 63;
/// Longest filter.
pub const max_filter_len: usize = 127;
/// Longest column title.
pub const max_title_len: usize = 47;
/// How many columns one table has.
pub const max_columns: usize = 12;

/// One column of a table.
pub const Column = struct {
    /// The words of its header; `@key` looks them up in strings.json.
    title: [max_title_len + 1]u8 = @splat(0),
    title_len: u8 = 0,
    /// The row's value it shows (`price`), or a line with several
    /// (`{item.price:,} gold`).
    value: [max_value_len + 1]u8 = @splat(0),
    value_len: u8 = 0,
    /// Its width in pixels at 1080p; 0 shares what the others leave.
    width: f32 = 0,
    text_align: ui_common.TextAlign = .left,
    /// Pressing the header sorts by it, and again the other way round.
    sort: bool = true,

    pub fn getTitle(self: *const Column) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn getValue(self: *const Column) []const u8 {
        return self.value[0..self.value_len];
    }
};

pub const List = struct {
    /// The table it shows: a name a script sets, a JSON file, or a component's
    /// rows (the file header).
    items: [ui_common.max_source_len + 1]u8 = @splat(0),
    items_len: u8 = 0,
    layout: Layout = .list,
    /// A grid: how many cells side by side; 0 is as many as fit.
    across: i32 = 0,
    /// A row's height in pixels at 1080p; 0 takes the template's own (a table's
    /// with no template: the theme's button height).
    row_height: f32 = 0,
    /// Space between rows, and between a grid's cells, pixels at 1080p.
    gap: f32 = 4,
    /// Space between the list's edge and its rows; −1 takes the style's (none
    /// without one).
    padding: f32 = -1,
    select: Select = .none,
    /// What it is sorted by: `-price, name` is the dearest first, then by name;
    /// `{Order.value}` is what a drop-down beside it says. Empty keeps the
    /// table's own order.
    sort: [max_value_len + 1]u8 = @splat(0),
    sort_len: u8 = 0,
    /// Which rows it shows: `name ~ {search}; level >= 10`. Empty is all of them.
    filter: [max_filter_len + 1]u8 = @splat(0),
    filter_len: u8 = 0,
    /// Shown in the middle when there is no row to show.
    empty_text: [max_filter_len + 1]u8 = @splat(0),
    empty_text_len: u8 = 0,
    /// Stay at the last row while the player has not scrolled away: a chat.
    follow: bool = false,
    /// The theme's style for the box behind the rows, and for a row.
    style: ui_common.StyleText = @splat(0),
    style_len: u8 = 0,
    row_style: ui_common.StyleText = component_meta.fixedString(ui_common.max_style_len + 1, "row"),
    row_style_len: u8 = "row".len,
    /// A table's columns, left to right.
    columns: [max_columns]Column = @splat(.{}),
    column_count: u8 = 0,
    /// What happens on `select`, `activate` and `focus`; `{item.id}` in a row's
    /// target or value is the row it happened to.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 600, 400, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    pub fn getItems(self: *const List) []const u8 {
        return self.items[0..self.items_len];
    }

    pub fn setItems(self: *List, text: []const u8) void {
        ui_common.setString(&self.items, &self.items_len, text);
    }

    pub fn getSort(self: *const List) []const u8 {
        return self.sort[0..self.sort_len];
    }

    pub fn setSort(self: *List, text: []const u8) void {
        ui_common.setString(&self.sort, &self.sort_len, text);
    }

    pub fn getFilter(self: *const List) []const u8 {
        return self.filter[0..self.filter_len];
    }

    pub fn setFilter(self: *List, text: []const u8) void {
        ui_common.setString(&self.filter, &self.filter_len, text);
    }

    pub fn getEmptyText(self: *const List) []const u8 {
        return self.empty_text[0..self.empty_text_len];
    }

    pub fn getStyle(self: *const List) []const u8 {
        return self.style[0..self.style_len];
    }

    pub fn getRowStyle(self: *const List) []const u8 {
        return self.row_style[0..self.row_style_len];
    }

    pub fn getColumns(self: *const List) []const Column {
        return self.columns[0..@min(self.column_count, max_columns)];
    }

    /// Whether pressing one of its rows does something: it chooses the row, or the list has
    /// a reaction to that.
    pub fn takesPress(self: *const List) bool {
        if (self.select != .none) return true;
        for (self.reactions[0..@min(self.reaction_count, reactions.capacity)]) |*row| {
            if (row.on == .activate or row.on == .click) return true;
        }
        return false;
    }

    /// Add a column. False when the table has as many as it holds.
    pub fn addColumn(self: *List, title: []const u8, value: []const u8, width: f32) bool {
        if (self.column_count >= max_columns) return false;
        const column = &self.columns[self.column_count];
        column.* = .{ .width = width };
        ui_common.setString(&column.title, &column.title_len, title);
        ui_common.setString(&column.value, &column.value_len, value);
        self.column_count += 1;
        return true;
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "items", .display_name = "Items", .field_type = .string, .len_field = "items_len", .tooltip = "The table it shows: a name a script sets with zigame.ui.set_items, a file (data/gear.json#weapons), a component's rows (Player/Inventory.items) or every entity with a component (*/Health)." },
    .{ .name = "layout", .display_name = "Layout", .field_type = .enum_field, .tooltip = "list (one under the other), grid (cells side by side) or table (a header with a cell for every column)." },
    .{ .name = "across", .display_name = "Across", .field_type = .int, .min = 0, .max = 64, .tooltip = "A grid: how many cells side by side; 0 is as many as fit." },
    .{ .name = "row_height", .display_name = "Row height", .field_type = .float, .min = 0, .max = 2048, .speed = 1.0, .tooltip = "A row's height in pixels at 1080p; 0 takes the template's own." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "Space between rows, and between a grid's cells, in pixels at 1080p." },
    .{ .name = "padding", .display_name = "Padding", .field_type = .float, .min = -1, .max = 512, .speed = 0.5, .tooltip = "Space between the list's edge and its rows, in pixels at 1080p; -1 takes the style's." },
    .{ .name = "select", .display_name = "Select", .field_type = .enum_field, .tooltip = "What pressing a row does: none (only the list's reaction to activate), one (it is the chosen one), many (choose or let go), focused (the row with the focus is always chosen)." },
    .{ .name = "sort", .display_name = "Sort", .field_type = .string, .len_field = "sort_len", .tooltip = "What it is sorted by: -price, name is the dearest first, then by name; {Order.value} goes by the drop-down Order. Empty keeps the table's order." },
    .{ .name = "filter", .display_name = "Filter", .field_type = .string, .len_field = "filter_len", .tooltip = "Which rows it shows: name ~ {search}; level >= 10. A clause held against an empty value lets every row through. In a list that stands in a row, who = {item.id} asks for what belongs to that row." },
    .{ .name = "empty_text", .display_name = "Empty text", .field_type = .string, .len_field = "empty_text_len", .tooltip = "Shown when there is no row to show; @key looks it up in strings.json." },
    .{ .name = "follow", .display_name = "Follow", .field_type = .bool, .tooltip = "Stay at the last row while the player has not scrolled away: a chat." },
    .{ .name = "style", .display_name = "Style", .field_type = .string, .len_field = "style_len", .tooltip = "The theme's style for the box behind the rows. Empty takes the one named list when the theme has it." },
    .{ .name = "row_style", .display_name = "Row style", .field_type = .string, .len_field = "row_style_len", .tooltip = "The theme's style for a row; its selected, hover and focus parts say how a row looks then." },
};

const column_fields = [_]FieldDescriptor{
    .{ .name = "title", .display_name = "Title", .field_type = .string, .len_field = "title_len", .tooltip = "The words of the header; @key looks them up in strings.json." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .tooltip = "The row's value the column shows (price), or a line with several ({item.price:,} gold)." },
    .{ .name = "width", .display_name = "Width", .field_type = .float, .min = 0, .max = 4096, .speed = 1.0, .tooltip = "Width in pixels at 1080p; 0 shares what the other columns leave." },
    .{ .name = "text_align", .display_name = "Align", .field_type = .enum_field, .tooltip = "Where the words sit in the column: left, center or right." },
    .{ .name = "sort", .display_name = "Sort", .field_type = .bool, .tooltip = "Pressing the header sorts by this column, and again the other way round." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{
    .{
        .name = "columns",
        .display_name = "Columns",
        .row_name = "Column",
        .count_field = "column_count",
        .fields = &column_fields,
        .tooltip = "A table's columns, left to right.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(List, .{
    .name = "List",
    .category = "UI",
    .description = "A bag, a shop, a chat, a leaderboard: many things of one kind on a screen. Its first child is drawn for every row of a table, with {item.name} for the row's values; it scrolls, filters, sorts and keeps what is chosen, and only draws the rows in sight.",
    .also = "inventory bag shop grid table rows items leaderboard",
}, &fields, &rows);
