//! **Screen** — the root of one `ui/<name>.json` (docs/UI.md → "Screens").
//!
//! A screen is an ordinary scene file: entities, components, the same
//! serialisation, the same drawer, the same `load_scene` / `save_scene`. What
//! makes it a screen is one entity carrying this component — the widgets under
//! it are laid out against the window instead of against the world, and the
//! Session can show and hide the whole file at once.
//!
//! Three flags decide how a shown screen behaves towards the game underneath:
//!
//!  - `pauses_world` freezes physics, behaviours and scripts while it is up
//!    (a pause menu, a title screen);
//!  - `captures_input` mutes the game's own actions, so the same `right` that
//!    walks the player does nothing while a menu has it (the `ui_*` actions
//!    always reach the screen);
//!  - `order` decides which screen draws over which when two are up.
//!
//! It emits `screen_shown` and `screen_hidden` as custom events, so a reaction
//! row can start the music when the title comes up.
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Longest screen name (`title`, `pause`, `game_over`, `hud`, …).
pub const max_name_len: usize = 31;

/// The custom event a screen emits when it comes up.
pub const shown_event = "screen_shown";
/// …and when it goes away.
pub const hidden_event = "screen_hidden";

pub const Screen = struct {
    /// What this screen is called: the name `show_screen`, `hide_screen` and
    /// the `Screens` list use. Empty falls back to the file's own name.
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// Freeze the game while this screen is up.
    pauses_world: bool = true,
    /// Mute the game's own actions while this screen is up; `ui_up`,
    /// `ui_down`, `ui_left`, `ui_right`, `ui_accept` and `ui_back` still reach
    /// it.
    captures_input: bool = true,
    /// Which screen draws over which: higher is nearer the front.
    order: i32 = 0,
    /// Dim what is behind it by this much, 0…1 (a pause menu over the game).
    dim: f32 = 0,
    /// What happens on `screen_shown` and `screen_hidden`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn getName(self: *const Screen) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *Screen, text: []const u8) void {
        const room = @min(text.len, max_name_len);
        @memcpy(self.name[0..room], text[0..room]);
        self.name[room] = 0;
        self.name_len = @intCast(room);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What this screen is called: what show_screen and the Screens list name. Empty uses the file's own name." },
    .{ .name = "pauses_world", .display_name = "Pauses world", .field_type = .bool, .tooltip = "Freeze physics, behaviours and scripts while this screen is up." },
    .{ .name = "captures_input", .display_name = "Captures input", .field_type = .bool, .tooltip = "Mute the game's own actions while this screen is up; the ui_ actions still reach it." },
    .{ .name = "order", .display_name = "Order", .field_type = .int, .tooltip = "Which screen draws over which when two are up: higher is nearer the front." },
    .{ .name = "dim", .display_name = "Dim", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "Darken what is behind this screen by this much, 0 to 1." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Screen, .{
    .name = "Screen",
    .category = "UI",
    .description = "The root of a ui/<name>.json screen: what it is called, whether it pauses the game and captures input, and what it draws over. It emits screen_shown and screen_hidden.",
}, &fields, &rows);
