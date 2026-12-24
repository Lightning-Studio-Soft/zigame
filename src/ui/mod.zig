//! **The UI layer** (docs/UI.md) — screens, widgets, the theme and the strings
//! table, all of it pure: no GPU, no dvui, no fonts.
//!
//! What lives where:
//!
//! | file | what it owns |
//! | --- | --- |
//! | `theme.zig` | `project.json`'s `theme`, the three presets, colour roles |
//! | `strings.zig` | `strings.json` and `@key` resolution |
//! | `bindings.zig` | what a widget SHOWS: `@key`, `{variable}`, `Component.field` |
//! | `layout.zig` | a screen's world + a window size → a list of rectangles |
//! | `navigation.zig` | where the focus goes next, by position |
//! | `stack.zig` | the screens that are up, each its own world |
//! | `dump.zig` | those rectangles through the editor's layout lint |
//! | `world_label.zig` | a `Label` projected over the entity it names |
//! | `save_slots.zig` | the slot picker: saves in, rows of buttons out, presses in, loads and deletes out |
//!
//! The widgets themselves are components (`src/components/{panel,bar,ui_image,
//! button,text,screen,screens}.zig`), so serialisation, the schema, the
//! inspector, the MCP tools and `zigame check` are generic over them exactly
//! like every other component — nothing in this folder knows how a `Panel` is
//! written to a file.
//!
//! The one thing that is NOT here is drawing: `gpu/hud_dvui.zig` paints the
//! nodes this folder produces, in the editor's preview, in a screenshot and in
//! `zigame run` alike.

pub const theme = @import("theme.zig");
pub const strings = @import("strings.zig");
pub const bindings = @import("bindings.zig");
pub const layout = @import("layout.zig");
pub const navigation = @import("navigation.zig");
pub const stack = @import("stack.zig");
pub const dump = @import("dump.zig");
pub const world_label = @import("world_label.zig");
pub const save_slots = @import("save_slots.zig");
/// The settings page: how the player's controls and options are in, rows of widgets out, a press in, a change out.
pub const settings_page = @import("settings_page.zig");
/// A picture of a button between the words of a line: how it is written, and read again.
pub const button_run = @import("button_run.zig");
pub const enlarge = @import("enlarge.zig");
/// What each of those pictures is drawn from.
pub const button_picture = @import("button_picture.zig");
/// `{action:jump}` in a line: which button that is, for whoever holds what.
pub const button_prompt = @import("button_prompt.zig");
/// The level select: the game's levels in, rows of buttons out, a press in, a level start out.
pub const level_select = @import("level_select.zig");
/// A player's option (a volume, full screen) as widgets, and the presses that change it.
pub const setting_rows = @import("setting_rows.zig");
/// The credits: the records of credits.json in, lines of text out.
pub const credits_rows = @import("credits_rows.zig");
/// What there is to say of a screen, for a player who hears the menus.
pub const read_aloud = @import("read_aloud.zig");

pub const Theme = theme.Theme;
pub const Table = strings.Table;
pub const Node = layout.Node;
pub const Rect = layout.Rect;
pub const Stack = stack.Stack;
pub const Instance = stack.Instance;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    // `refAllDecls` is not recursive, so a file reached only through one of the
    // namespaces above would never have its `test` block analysed (the trap
    // `src/core.zig` documents). Name each one.
    _ = theme;
    _ = strings;
    _ = bindings;
    _ = layout;
    _ = navigation;
    _ = stack;
    _ = dump;
    _ = world_label;
    _ = save_slots;
    _ = settings_page;
    _ = button_run;
    _ = button_picture;
    _ = button_prompt;
    _ = level_select;
    _ = setting_rows;
    _ = credits_rows;
    // The templates' own screens, as format fixtures (they are scene files).
    _ = @import("template_screens_tests.zig");
}
