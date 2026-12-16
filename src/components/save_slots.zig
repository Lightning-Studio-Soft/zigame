//! **SaveSlots** — the saved games, as a widget a person picks from
//! (docs/UI.md → "Saved games: the slot picker", docs/PROJECT_FORMAT.md →
//! "Saves").
//!
//! One component a non-developer adds from the palette and a title screen has a
//! working picker: the saves listed newest first (`list_saves`), each row a
//! Load button and a Delete button, or — in `latest` mode — a single Continue
//! button for the newest one. The rows are ordinary `Button`s the Session
//! makes under this entity when the screen is shown (`src/ui/save_slots.zig`),
//! so the focus walk, the pointer, the keyboard, the gamepad, the theme, the
//! layout lint and the painter all treat them like every other button, and the
//! screen FILE never holds them: what is saved is this one component.
//!
//! **What a pick does is a reaction row.** Loading the slot is the widget's
//! own job; what happens next — hide the title, show the HUD — is this
//! component's `reactions` table, run on `click` right after the load is asked
//! for. So "Continue starts the game" is the same two rows the Play button
//! has, with nothing to type about slots.
//!
//! **Delete asks twice.** The first press turns the row into "Delete slot?"
//! with the button reading Confirm; a second press — not a double-click, which
//! is too fast to count — deletes it. Moving the focus away or `ui_back`
//! takes the question back.
//!
//! **No clock is saved.** A save's bytes are deterministic; "when" is the
//! file's modified time (`list_saves`), which is also what "newest first" and
//! "latest" mean.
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

/// What the widget shows.
pub const Mode = enum(u8) {
    /// Every save, newest first, a row each: Load, and Delete.
    list = 0,
    /// One button for the newest save that can be read — a title screen's
    /// Continue. With no save at all it takes no room and draws nothing.
    latest = 1,
};

/// Longest line template (`row_text`, `empty_text`, `prompt_text`).
pub const max_line_len: usize = 63;
/// Longest button word (`delete_text`, `confirm_text`).
pub const max_word_len: usize = 23;
/// Longest slot name a row remembers (`save.max_slot_len`).
pub const max_slot_len: usize = 48;
/// How many rows a list may show: a screen is a menu, not a file browser.
pub const max_rows_limit: usize = 8;
/// No row is waiting for a delete confirmation.
pub const no_row: u8 = 0xff;

/// One save the widget is showing. Runtime only: the Session fills these in
/// from `list_saves` when the screen comes up and whenever a save is written or
/// deleted.
pub const Shown = struct {
    slot: [max_slot_len + 1]u8 = @splat(0),
    slot_len: u8 = 0,
    /// The row's box (a `Panel`), the Load button and the Delete button, all
    /// children this widget made. `null_entity` when there is none.
    container: Entity = null_entity,
    load: Entity = null_entity,
    delete: Entity = null_entity,
    /// The file is there but cannot be read: the row says so and cannot load.
    damaged: bool = false,

    pub fn getSlot(self: *const Shown) []const u8 {
        return self.slot[0..self.slot_len];
    }
};

pub const SaveSlots = struct {
    mode: Mode = .list,
    /// What a slot's button says. `{slot}`, `{scene}`, `{playtime}` and `{when}`
    /// are filled in from the save; `@key` looks the line up in strings.json
    /// first.
    row_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "{slot} · {playtime}"),
    row_text_len: u8 = "{slot} · {playtime}".len,
    /// Shown in a list with no saves. Empty takes no room at all.
    empty_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "No saved games"),
    empty_text_len: u8 = "No saved games".len,
    /// The delete button on each row. Empty leaves it out: a list that only
    /// loads.
    delete_text: [max_word_len + 1]u8 = component_meta.fixedString(max_word_len + 1, "Delete"),
    delete_text_len: u8 = "Delete".len,
    /// What the delete button says once pressed; pressing it again deletes.
    confirm_text: [max_word_len + 1]u8 = component_meta.fixedString(max_word_len + 1, "Confirm"),
    confirm_text_len: u8 = "Confirm".len,
    /// What the row says while its delete waits for the second press.
    prompt_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "Delete {slot}?"),
    prompt_text_len: u8 = "Delete {slot}?".len,
    /// At most this many saves are listed, newest first.
    max_rows: u8 = 4,
    /// A row's height in pixels at 1080p; 0 takes the theme's button height.
    row_height: f32 = 0,
    /// Space between rows, pixels at 1080p.
    gap: f32 = 12,
    /// What happens once a slot has been picked and its load asked for, on
    /// `click`: typically hide this screen and show the HUD.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    // ─── The eight every widget has (`ui_common.zig`) ────────────────────
    anchor: Anchor = .center,
    pivot: Anchor = .center,
    offset: math.Vec = .{ 0, 0, 0, 0 },
    size: math.Vec = .{ 720, 0, 0, 0 },
    width_mode: SizeMode = .pixels,
    height_mode: SizeMode = .pixels,
    safe_area: bool = false,
    visible: bool = true,

    // ─── Runtime only (never serialised, never in the digest) ────────────
    /// The rows have been made from a save list (a shown screen); off in a
    /// screen file open in the editor, which draws a placeholder instead.
    expanded: bool = false,
    /// The Session's save-list revision the rows were made from.
    revision: u32 = 0,
    /// Nothing to show and nothing to say: the layout skips it, so a title's
    /// Continue takes no room before the first save exists.
    collapsed: bool = false,
    shown: [max_rows_limit]Shown = @splat(.{}),
    shown_count: u8 = 0,
    /// The `Text` child that says there are no saves, or `null_entity`.
    empty_entity: Entity = null_entity,
    /// Which row's delete is waiting for its second press (`no_row` for none),
    /// and for how many UI frames it has been.
    armed: u8 = no_row,
    armed_frames: u16 = 0,
    /// The armed row's own words, kept while the question stands in for them.
    kept_label: [ui_common.max_text_len + 1]u8 = @splat(0),
    kept_label_len: u8 = 0,

    pub fn getRowText(self: *const SaveSlots) []const u8 {
        return self.row_text[0..self.row_text_len];
    }

    pub fn getEmptyText(self: *const SaveSlots) []const u8 {
        return self.empty_text[0..self.empty_text_len];
    }

    pub fn getDeleteText(self: *const SaveSlots) []const u8 {
        return self.delete_text[0..self.delete_text_len];
    }

    pub fn getConfirmText(self: *const SaveSlots) []const u8 {
        return self.confirm_text[0..self.confirm_text_len];
    }

    pub fn getPromptText(self: *const SaveSlots) []const u8 {
        return self.prompt_text[0..self.prompt_text_len];
    }

    pub fn setRowText(self: *SaveSlots, text: []const u8) void {
        ui_common.setString(&self.row_text, &self.row_text_len, text);
    }

    pub fn setEmptyText(self: *SaveSlots, text: []const u8) void {
        ui_common.setString(&self.empty_text, &self.empty_text_len, text);
    }

    pub fn setDeleteText(self: *SaveSlots, text: []const u8) void {
        ui_common.setString(&self.delete_text, &self.delete_text_len, text);
    }

    /// The rows it is showing right now.
    pub fn shownRows(self: *const SaveSlots) []const Shown {
        return self.shown[0..@min(self.shown_count, max_rows_limit)];
    }

    /// How many rows the widget is tall: the rows it made once it has made
    /// them (the empty line counts as one), otherwise what it WOULD show at
    /// most — which is what the editor's placeholder reserves.
    pub fn rowSpan(self: *const SaveSlots) usize {
        if (self.mode == .latest) return 1;
        if (self.expanded) return @max(@as(usize, self.shown_count), 1);
        return @max(@min(@as(usize, self.max_rows), max_rows_limit), 1);
    }

    /// The row a generated entity belongs to, and whether it is the Delete.
    pub fn rowOf(self: *const SaveSlots, entity: Entity) ?struct { index: u8, delete: bool } {
        if (entity == null_entity) return null;
        for (self.shownRows(), 0..) |row, index| {
            if (row.load == entity or row.container == entity) return .{ .index = @intCast(index), .delete = false };
            if (row.delete == entity) return .{ .index = @intCast(index), .delete = true };
        }
        return null;
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "list shows every save, newest first, with Load and Delete; latest is one Continue button for the newest save, and takes no room when there is none." },
    .{ .name = "row_text", .display_name = "Row text", .field_type = .string, .len_field = "row_text_len", .tooltip = "What a slot's button says: {slot}, {scene}, {playtime} and {when} come from the save; @key looks the line up in strings.json." },
    .{ .name = "empty_text", .display_name = "Empty text", .field_type = .string, .len_field = "empty_text_len", .tooltip = "Shown in a list with no saves. Empty takes no room at all." },
    .{ .name = "delete_text", .display_name = "Delete text", .field_type = .string, .len_field = "delete_text_len", .tooltip = "The delete button on each row. Empty leaves it out: a list that only loads." },
    .{ .name = "confirm_text", .display_name = "Confirm text", .field_type = .string, .len_field = "confirm_text_len", .tooltip = "What the delete button says once pressed; pressing it again deletes the save." },
    .{ .name = "prompt_text", .display_name = "Prompt text", .field_type = .string, .len_field = "prompt_text_len", .tooltip = "What the row says while a delete waits for the second press. {slot} is the save's name." },
    .{ .name = "max_rows", .display_name = "Max rows", .field_type = .int, .min = 1, .max = max_rows_limit, .tooltip = "At most this many saves are listed, newest first. There is no scrolling: a screen is a menu." },
    .{ .name = "row_height", .display_name = "Row height", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "A row's height in pixels at 1080p; 0 takes the theme's button height." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 128, .speed = 0.5, .tooltip = "Space between rows, pixels at 1080p." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(SaveSlots, .{
    .name = "SaveSlots",
    .category = "UI",
    .description = "The saved games as buttons: every save newest first with Load and Delete (asked twice), or one Continue for the newest. It emits click after a slot's load is asked for, so a reaction row does the rest.",
}, &fields, &rows);
