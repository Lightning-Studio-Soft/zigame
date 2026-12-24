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
//!  - `layer` and `order` decide which screen draws over which when two are up.
//!
//! A bag or a chat stays open while the game goes on: it captures nothing, and
//! `interactive` says what of it answers all the same.
//!
//! It emits `screen_shown` and `screen_hidden` as custom events, so a reaction
//! row can start the music when the title comes up.
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Longest screen name (`title`, `pause`, `game_over`, `hud`, …).
pub const max_name_len: usize = 31;

/// The custom event a screen emits when it comes up.
pub const shown_event = "screen_shown";
/// …and when it goes away.
pub const hidden_event = "screen_hidden";

/// Which sheet of glass a screen is on, back to front. Nothing in a lower layer
/// is ever drawn over a higher one, whatever its `order` and whenever it came
/// up: a question stays over a menu, a menu over the windows of the game.
pub const Layer = enum(u8) {
    /// Under everything: health, ammo, a minimap.
    hud = 0,
    /// Windows the player opens while the game goes on: a bag, a map, a chat.
    window = 1,
    /// Menus, and every screen that does not say.
    screen = 2,
    /// Questions and other things that must be answered first.
    dialog = 3,
    /// Over everything: messages, a tutorial's hint.
    overlay = 4,
};

/// What a screen that leaves the game its input answers to all the same.
pub const Interactive = enum(u8) {
    /// Nothing: health, ammo, a minimap.
    none = 0,
    /// The mouse and a finger: its buttons, lists and fields work, and a press
    /// that begins on it is not also a shot.
    pointer = 1,
    /// Those, and the d-pad and the buttons of a pad (the arrow keys, Enter and
    /// Backspace): they walk it. The sticks and every other key stay the game's.
    focus = 2,
};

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
    /// The layer it is drawn in; `order` sorts the screens of one layer.
    layer: Layer = .screen,
    /// What it answers to while the game keeps its input (`captures_input` off).
    interactive: Interactive = .none,
    /// The widget the focus begins on, by its name. Empty is the first thing there is.
    focus: ui_common.SourceText = @splat(0),
    focus_len: u8 = 0,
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

    pub fn getFocus(self: *const Screen) []const u8 {
        return self.focus[0..self.focus_len];
    }

    pub fn setFocus(self: *Screen, widget: []const u8) void {
        ui_common.setString(&self.focus, &self.focus_len, widget);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What this screen is called: what show_screen and the Screens list name. Empty uses the file's own name." },
    .{ .name = "pauses_world", .display_name = "Pauses world", .field_type = .bool, .tooltip = "Freeze physics, behaviours and scripts while this screen is up." },
    .{ .name = "captures_input", .display_name = "Captures input", .field_type = .bool, .tooltip = "Mute the game's own actions while this screen is up; the ui_ actions still reach it." },
    .{ .name = "order", .display_name = "Order", .field_type = .int, .tooltip = "Which screen draws over which when two of one layer are up: higher is nearer the front." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "What it is always over and under, back to front: hud, window (a bag, a map), screen (a menu), dialog (a question), overlay (a message over everything)." },
    .{ .name = "interactive", .display_name = "Interactive", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "With captures_input off: none (a HUD), pointer (its buttons and lists answer the mouse while the game plays on), focus (also a pad's d-pad, A and B; the sticks stay the game's)." },
    .{ .name = "focus", .display_name = "Focus", .field_type = .string, .len_field = "focus_len", .omit_default = true, .since = "1.1.0", .tooltip = "The widget the keys and a pad begin on, by its name: a list, a button, a panel (the first thing in it). Empty is the topmost thing on the screen." },
    .{ .name = "dim", .display_name = "Dim", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "Darken what is behind this screen by this much, 0 to 1." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Screen, .{
    .name = "Screen",
    .category = "UI",
    .description = "The root of a ui/<name>.json screen: what it is called, whether it pauses the game and captures input, and what it draws over. It emits screen_shown and screen_hidden.",
}, &fields, &rows);
