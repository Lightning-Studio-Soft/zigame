//! **Credits** — who made what the game uses, on a screen (docs/UI.md ->
//! "Credits", docs/ASSETS.md -> "Credits and licences").
//!
//! One component on a credits screen and the game credits every asset the way
//! its licence asks: one line per record of the project's `credits.json` (the
//! file every import with a licence writes), in the file's order. The lines
//! are ordinary `Text` widgets the Session makes under this entity when the
//! screen is shown (`src/ui/credits_rows.zig`); the screen file holds the one
//! component, so a kit imported tomorrow is on the credits screen tomorrow
//! with nothing edited.
//!
//! `row_text` is a template: `{credit}` is the record's own attribution when
//! it has one (a CC-BY asset's required notice) and "Title by Author (Licence)"
//! when it does not; `{title}`, `{author}`, `{license}` and `{source}` are the
//! record's fields.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const Anchor = ui_common.Anchor;
pub const SizeMode = ui_common.SizeMode;

/// Longest line template.
pub const max_line_len: usize = 63;
/// How many lines one widget may show: a screen is a page, not a scroll.
pub const max_rows_limit: usize = 24;

pub const Credits = struct {
    /// What each record's line says: `{credit}`, `{title}`, `{author}`,
    /// `{license}`, `{source}`; `@key` looks the line up in strings.json.
    row_text: [max_line_len + 1]u8 = component_meta.fixedString(max_line_len + 1, "{credit}"),
    row_text_len: u8 = "{credit}".len,
    /// Shown when the project credits nothing. Empty takes no room at all.
    empty_text: [max_line_len + 1]u8 = @splat(0),
    empty_text_len: u8 = 0,
    /// At most this many lines, in the file's order.
    max_rows: u8 = 12,
    /// A line's height in pixels at 1080p.
    row_height: f32 = 40,
    /// Space between lines, pixels at 1080p.
    gap: f32 = 4,
    /// Text height in pixels at 1080p; 0 takes the theme's.
    text_size: f32 = 24,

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
    /// The lines have been made (a shown screen); off in a screen file open
    /// in the editor, which draws a placeholder instead.
    expanded: bool = false,
    /// How many lines it made.
    shown_count: u8 = 0,

    pub fn getRowText(self: *const Credits) []const u8 {
        return self.row_text[0..self.row_text_len];
    }

    pub fn getEmptyText(self: *const Credits) []const u8 {
        return self.empty_text[0..self.empty_text_len];
    }

    /// How many lines tall it is: what it made, or the most it would show.
    pub fn rowSpan(self: *const Credits) usize {
        if (self.expanded) return @max(@as(usize, self.shown_count), 1);
        return @max(@min(@as(usize, self.max_rows), max_rows_limit), 1);
    }
};

const own_fields = [_]FieldDescriptor{
    .{ .name = "row_text", .display_name = "Row text", .field_type = .string, .len_field = "row_text_len", .tooltip = "Each credit's line: {credit} is the record's attribution, or Title by Author (Licence); {title}, {author}, {license} and {source} are its fields." },
    .{ .name = "empty_text", .display_name = "Empty text", .field_type = .string, .len_field = "empty_text_len", .tooltip = "Shown when the project credits nothing (no credits.json). Empty takes no room." },
    .{ .name = "max_rows", .display_name = "Max rows", .field_type = .int, .min = 1, .max = max_rows_limit, .tooltip = "At most this many lines, in credits.json's order. There is no scrolling: a screen is a page." },
    .{ .name = "row_height", .display_name = "Row height", .field_type = .float, .min = 8, .max = 256, .speed = 0.5, .tooltip = "A line's height in pixels at 1080p." },
    .{ .name = "gap", .display_name = "Gap", .field_type = .float, .min = 0, .max = 128, .speed = 0.5, .tooltip = "Space between lines, pixels at 1080p." },
    .{ .name = "text_size", .display_name = "Text size", .field_type = .float, .min = 0, .max = 256, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; 0 takes the theme's." },
};

pub const fields = ui_common.withCommon(&own_fields);

pub const meta = component_meta.describe(Credits, .{
    .name = "Credits",
    .category = "UI",
    .description = "Who made what the game uses: one line per record of credits.json (each asset's or kit's author and licence, its attribution when the licence asks for one), so a credits screen is never out of date.",
}, &fields);
