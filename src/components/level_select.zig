//! **LevelSelect** — the game's levels as a menu a player picks from
//! (docs/UI.md -> "The level select", docs/PROJECT_FORMAT.md -> "Levels and
//! progression").
//!
//! One component on a screen and the level select works: the start scene's
//! `Levels` list in play order, each row a button that starts its level — or
//! greyed out and unpressable while it is locked — saying what the player
//! earned there (`{best_time}`, `{best_score}`). The rows are ordinary
//! `Button`s the Session makes under this entity when the screen is shown and
//! again whenever the progress changes (`src/ui/level_select.zig`), so the
//! focus walk, the pointer, the keyboard, the gamepad, the theme, the layout
//! lint and the painter all treat them like any other button, and the screen
//! FILE holds only this one component — the `SaveSlots` arrangement.
//!
//! **What a pick does is a level start, then a reaction row.** Pressing a row
//! asks for `start_level` of that level (the menus come down and the HUD goes
//! up on their own, `Levels`), then runs this component's own `click` rows —
//! a sound, a variable — as if it had been clicked.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");
const levels_mod = @import("levels.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;

/// Longest line template (`row_text`, `done_text`, `locked_text`).
pub const max_line_len: usize = 63;
/// How many rows the widget may show: every level a `Levels` list holds.
pub const max_rows_limit: usize = levels_mod.capacity;

/// One level row the widget is showing. Runtime only: the Session fills these
/// in from the `Levels` list and the player's progress.
pub const Shown = struct {
    /// The level's index in the `Levels` list.
    index: u8 = 0,
    /// The button this widget made for it.
    button: Entity = null_entity,
    /// Locked: shown, greyed out, not pressable.
    locked: bool = false,
};

pub const LevelSelect = struct {
    /// What an open level's button says: `{number}`, `{name}`, `{best_time}`,
    /// `{best_score}` and `{scene}` come from the level; `@key` looks the
    /// line up in strings.json first.
    row_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "{number}. {name}"),
    row_text_len: u8 = "{number}. {name}".len,
    /// What a completed level's button says.
    done_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "{number}. {name} - best {best_time}"),
    done_text_len: u8 = "{number}. {name} - best {best_time}".len,
    /// What a locked level's button says.
    locked_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "{number}. Locked"),
    locked_text_len: u8 = "{number}. Locked".len,
    /// At most this many levels are listed, in play order.
    max_rows: u8 = 8,
    /// A row's height in pixels at 1080p; 0 takes the theme's button height.
    row_height: f32 = 0,
    /// Space between rows, pixels at 1080p.
    gap: f32 = 12,
    /// What happens once a level has been picked and its start asked for, on
    /// `click`: a sound, a variable.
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
    /// The rows have been made (a shown screen); off in a screen file open
    /// in the editor, which draws a placeholder instead.
    expanded: bool = false,
    /// The progress revision the rows were made from.
    revision: u32 = 0,
    shown: [max_rows_limit]Shown = @splat(.{}),
    shown_count: u8 = 0,

    pub fn getRowText(self: *const LevelSelect) []const u8 {
        return self.row_text[0..self.row_text_len];
    }

    pub fn getDoneText(self: *const LevelSelect) []const u8 {
        return self.done_text[0..self.done_text_len];
    }

    pub fn getLockedText(self: *const LevelSelect) []const u8 {
        return self.locked_text[0..self.locked_text_len];
    }

    /// The rows it is showing right now.
    pub fn shownRows(self: *const LevelSelect) []const Shown {
        return self.shown[0..@min(self.shown_count, max_rows_limit)];
    }

    /// How many rows tall it is: the rows it made once it made them,
    /// otherwise the most it WOULD show — what the editor's placeholder
    /// reserves.
    pub fn rowSpan(self: *const LevelSelect) usize {
        if (self.expanded) return @max(@as(usize, self.shown_count), 1);
        return @max(@min(@as(usize, self.max_rows), max_rows_limit), 1);
    }

    /// The row a generated button belongs to.
    pub fn rowOf(self: *const LevelSelect, entity: Entity) ?Shown {
        if (entity == null_entity) return null;
        for (self.shownRows()) |row| {
            if (row.button == entity) return row;
        }
        return null;
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "row_text", .display_name = "Row text", .field_type = .string, .len_field = "row_text_len", .tooltip = "What an open level's button says: {number}, {name}, {best_time}, {best_score} and {scene} come from the level; @key looks the line up in strings.json." },
    .{ .name = "done_text", .display_name = "Done text", .field_type = .string, .len_field = "done_text_len", .tooltip = "What a completed level's button says, with the same {number}, {name}, {best_time}, {best_score} and {scene}." },
    .{ .name = "locked_text", .display_name = "Locked text", .field_type = .string, .len_field = "locked_text_len", .tooltip = "What a locked level's button says; a locked level is shown greyed out and cannot be pressed." },
    .{ .name = "max_rows", .display_name = "Max rows", .field_type = .int, .min = 1, .max = max_rows_limit, .tooltip = "At most this many levels are listed, in play order. There is no scrolling: a screen is a menu." },
    .{ .name = "row_height", .display_name = "Row height", .field_type = .float, .min = 0, .max = 512, .speed = 0.5, .tooltip = "A row's height in pixels at 1080p; 0 takes the theme's button height." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 128, .speed = 0.5, .tooltip = "Space between rows, pixels at 1080p." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(LevelSelect, .{
    .name = "LevelSelect",
    .category = "UI",
    .description = "The game's levels as buttons, in play order: an open level starts when pressed, a locked one is greyed out, a completed one shows its best time. It emits click after the level's start is asked for, so a reaction row can add a sound.",
}, &fields, &rows);
