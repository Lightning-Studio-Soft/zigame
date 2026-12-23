//! **SettingsPage** — the player's own controls and options as one widget
//! (docs/CONTROLS.md -> "The controls page").
//!
//! One component on a screen is the whole page: tabs along the top, a row for
//! each control with its key or button to change, clashes named with what to do
//! about them, sliders and switches for looking, holding, text size, colours,
//! shaking and subtitles, a line of help, Reset and Back. What it changes is
//! the player's own (`runtime/player_settings.zig`), never the project.
//!
//! The widgets are ordinary `Button`s, `Text`s and `Bar`s the Session makes
//! under this entity when the screen is shown (`src/ui/settings_page.zig`), so
//! the theme, the layout lint, the pointer, the keyboard and a controller treat
//! them like any other, and the screen FILE holds this one component: the
//! `SaveSlots` arrangement. There are as many rows as `rows` says and the list
//! moves through them.
//!
//! A game that wants its own page puts this on a screen of its own; one that
//! does nothing has the engine's two, shown by name: `controls` and
//! `accessibility`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;

/// The pages there are, in the order they come when `pages` is empty.
pub const Page = enum(u8) {
    /// What the keyboard and the mouse do.
    keyboard = 0,
    /// What a controller's buttons do, its shaking and its light.
    controller = 1,
    /// The speed and direction of looking, the sticks, aiming by turning.
    looking = 2,
    /// The buttons on the glass.
    touch = 3,
    /// Holding, the time a press may take, one hand, the game's speed.
    timing = 4,
    /// Text size, colours, shaking and flashing.
    seeing = 5,
    /// Subtitles and menus read aloud.
    hearing = 6,
};

pub const page_count = std.enums.values(Page).len;

/// Longest `pages`.
pub const max_pages_len: usize = 95;
/// The most rows in view.
pub const max_rows: usize = 12;
/// The buttons under the rows: Reset and Back, or a question's answers.
pub const max_answers: usize = 4;

/// The widgets one row of the list is made of, each shown when it is needed.
pub const RowWidgets = struct {
    /// The box they are in, lit while the row has the focus.
    panel: Entity = null_entity,
    heading: Entity = null_entity,
    name: Entity = null_entity,
    /// A control's two inputs.
    first: Entity = null_entity,
    second: Entity = null_entity,
    /// An option's value, over a bar when it is a number.
    bar: Entity = null_entity,
    value: Entity = null_entity,
};

/// Every widget the page made of itself.
pub const Widgets = struct {
    tabs: [page_count]Entity = @splat(null_entity),
    rows: [max_rows]RowWidgets = @splat(.{}),
    hint: Entity = null_entity,
    up: Entity = null_entity,
    down: Entity = null_entity,
    answers: [max_answers]Entity = @splat(null_entity),
};

pub const SettingsPage = struct {
    /// The pages it has, in their order, commas between them
    /// (`keyboard,controller`); empty is all of them.
    pages: [max_pages_len + 1]u8 = @splat(0),
    pages_len: u8 = 0,
    /// Whose settings it changes: 1 is player 1. 0 lets them say, on a row of
    /// its own, when more than one person plays at this machine.
    player: u8 = 0,
    /// How many rows are in view; the list moves when there are more.
    rows: u8 = 8,
    /// A row's height in pixels at 1080p; 0 takes the theme's button height.
    row_height: f32 = 0,
    /// Space between rows, pixels at 1080p.
    gap: f32 = 8,
    /// Whether it has a Back button of its own.
    back_button: bool = true,

    /// Run when one of its buttons is pressed (`click`) or takes the focus
    /// from another (`focus`): a menu's sounds.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 1200, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    // ─── Runtime only (never serialised, never in the digest) ────────────
    /// The widgets have been made (a shown screen); off in a screen file open
    /// in the editor, which draws a placeholder instead.
    expanded: bool = false,
    widgets: Widgets = .{},
    /// Which of its pages is open, and whose settings it shows (from 1; 0
    /// until it is first filled in).
    page: Page = .keyboard,
    who: u8 = 0,
    /// The line the focus is or was last on, which of its two inputs, and the
    /// first line in view.
    line: u16 = 0,
    cell: u8 = 0,
    top: u16 = 0,
    /// Reset was pressed once and asks for a second press.
    armed: bool = false,
    /// The focus goes to `line` when the page is next filled in, wherever it
    /// is now: that line's button may not be there before.
    refocus: bool = false,
    /// Where the focus was when it was last filled in.
    focused: Entity = null_entity,
    /// How many rows the window has room for, when that is fewer.
    fits: u8 = max_rows,

    pub fn getPages(self: *const SettingsPage) []const u8 {
        return self.pages[0..self.pages_len];
    }

    /// Its pages in their order; a word that is none is left out.
    pub fn listed(self: *const SettingsPage, buffer: *[page_count]Page) []const Page {
        var count: usize = 0;
        var words = std.mem.tokenizeAny(u8, self.getPages(), ", ");
        while (words.next()) |word| {
            const page = std.meta.stringToEnum(Page, word) orelse continue;
            if (count == page_count or std.mem.indexOfScalar(Page, buffer[0..count], page) != null) continue;
            buffer[count] = page;
            count += 1;
        }
        if (count != 0) return buffer[0..count];
        @memcpy(buffer, std.enums.values(Page));
        return buffer;
    }

    /// The first word of `pages` that is no page, or null.
    pub fn unknownPage(self: *const SettingsPage) ?[]const u8 {
        var words = std.mem.tokenizeAny(u8, self.getPages(), ", ");
        while (words.next()) |word| if (std.meta.stringToEnum(Page, word) == null) return word;
        return null;
    }

    /// The rows it is made with.
    pub fn made(self: *const SettingsPage) usize {
        return std.math.clamp(@as(usize, self.rows), 1, max_rows);
    }

    /// The rows it has in view: those, as far as the window has room for them.
    pub fn inView(self: *const SettingsPage) usize {
        return @max(@min(self.made(), self.fits), 1);
    }

    /// How many rows tall it is: the tabs, the list, the help and the buttons.
    pub fn rowSpan(self: *const SettingsPage) usize {
        return self.inView() + 3;
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "pages", .display_name = "Pages", .field_type = .string, .len_field = "pages_len", .tooltip = "Which pages it has and in what order, commas between them: keyboard, controller, looking, touch, timing, seeing, hearing. Empty is all of them." },
    .{ .name = "player", .display_name = "Player", .field_type = .int, .min = 0, .max = 8, .tooltip = "Whose settings it changes: 1 is player 1. 0 asks on a row of its own when more than one person plays at this machine." },
    .{ .name = "rows", .display_name = "Rows", .field_type = .int, .min = 1, .max = max_rows, .tooltip = "How many rows are in view. The list moves when there are more." },
    .{ .name = "row_height", .display_name = "Row height", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "A row's height in pixels at 1080p; 0 takes the theme's button height." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 128, .speed = 0.5, .tooltip = "Space between rows, pixels at 1080p." },
    .{ .name = "back_button", .display_name = "Back button", .field_type = .bool, .tooltip = "A Back button under the list, which goes back to the menu behind. Esc and a controller's B do that without one." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(SettingsPage, .{
    .name = "SettingsPage",
    .category = "UI",
    .description = "The player's own controls and options as a page: another key or button for each control with clashes shown, look speed and direction, holding or pressing once, text size, colour-blind modes, shaking, subtitles. It changes the player's settings beside the saves, never the project. The screens controls and accessibility are ready ones; this is for a page of the game's own. It emits click and focus for its reaction rows.",
}, &fields, &rows);

test {
    _ = @import("settings_page_tests.zig");
}
