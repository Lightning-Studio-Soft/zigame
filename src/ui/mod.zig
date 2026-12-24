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
//! | `data.zig` | the rows a list shows: named tables from Lua, a JSON file or a component |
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
/// The rows a list shows: named tables of a game's own things.
pub const data = @import("data.zig");
/// What is dragged from one place to another: the rules, and how it looks on the way.
pub const carry = @import("carry.zig");
pub const carry_layout = @import("carry_layout.zig");
/// Where a player put a window, how it is drawn, and the hands on it.
pub const windows = @import("windows.zig");
/// The languages a game speaks, and which of them a player gets.
pub const languages = @import("languages.zig");
/// What of a window a machine covers: a notch, what a television does not show.
pub const edges = @import("edges.zig");
pub const motions = @import("motions.zig");
pub const motion_layout = @import("motion_layout.zig");
pub const motion_paint = @import("motion_paint.zig");
pub const window_layout = @import("window_layout.zig");
pub const window_input = @import("window_input.zig");
pub const window_places = @import("window_places.zig");
pub const marks = @import("marks.zig");
/// How wide words are with no window: advances, kerning, line height.
pub const font_metrics = @import("font_metrics.zig");
/// The faces words are measured with, by name.
pub const fonts = @import("fonts.zig");
/// Words as lines: where a paragraph breaks.
pub const text_lines = @import("text_lines.zig");
pub const graphemes = @import("graphemes.zig");
pub const bidi = @import("bidi.zig");
pub const text_rules = @import("text_rules.zig");
pub const edit = @import("edit.zig");
pub const field_shape = @import("field_shape.zig");
pub const field_layout = @import("field_layout.zig");
pub const values = @import("values.zig");
pub const value_layout = @import("value_layout.zig");
pub const model_layout = @import("model_layout.zig");
pub const options = @import("options.zig");
pub const menus = @import("menus.zig");
pub const popup = @import("popup.zig");
/// Round bars and cooldowns, and the triangles they are drawn with.
pub const bar_layout = @import("bar_layout.zig");
pub const arc = @import("arc.zig");
/// The picture on a button.
pub const icon_layout = @import("icon_layout.zig");
/// The marks in a rich text, and its words, pictures and links as rectangles.
pub const rich = @import("rich.zig");
pub const rich_layout = @import("rich_layout.zig");
/// What a widget says of itself, and when.
pub const tips = @import("tips.zig");
pub const tip_input = @import("tip_input.zig");
pub const keyboard = @import("keyboard.zig");
pub const contrast = @import("contrast.zig");
/// Where a pad gets to on a screen, and what is wrong with one (`zigame screen check`).
pub const reach = @import("reach.zig");
pub const way = @import("way.zig");
pub const screen_rules = @import("screen_rules.zig");
pub const typing = @import("typing.zig");
/// The same rows out of a JSON file of the project.
pub const data_json = @import("data_json.zig");
/// …and out of a component's table, or the entities that carry one.
pub const data_source = @import("data_source.zig");
/// A line with values in it: `{item.name}`, `{coins:,}`.
pub const words = @import("words.zig");
/// Words compared whatever their case and accents.
pub const letters = @import("letters.zig");
/// What a filter asks of a row, and a widget of the game.
pub const conditions = @import("conditions.zig");
/// Which rows a list shows, and in what order.
pub const list_order = @import("list_order.zig");
/// How far a scroll area or a list is scrolled.
pub const scroll = @import("scroll.zig");
/// What a player is doing with a screen: scrolled, chosen, pointed at.
pub const view = @import("view.zig");
pub const interact = @import("interact.zig");
/// Where the focus goes next, by how a screen is built.
pub const walk = @import("walk.zig");
/// A screen's rectangles, kept from one frame to the next.
pub const kept = @import("kept.zig");
/// How a widget's own fields, its style and the theme become what is drawn.
pub const look = @import("look.zig");
/// A list's rows as rectangles: the ones in sight.
pub const list_layout = @import("list_layout.zig");
pub const names = @import("names.zig");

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
    _ = data;
    _ = carry;
    _ = carry_layout;
    _ = windows;
    _ = languages;
    _ = edges;
    _ = motions;
    _ = motion_layout;
    _ = motion_paint;
    _ = window_layout;
    _ = window_input;
    _ = window_places;
    _ = marks;
    _ = font_metrics;
    _ = fonts;
    _ = text_lines;
    _ = graphemes;
    _ = bidi;
    _ = text_rules;
    _ = edit;
    _ = field_shape;
    _ = field_layout;
    _ = values;
    _ = value_layout;
    _ = model_layout;
    _ = options;
    _ = menus;
    _ = popup;
    _ = bar_layout;
    _ = arc;
    _ = icon_layout;
    _ = rich;
    _ = rich_layout;
    _ = walk;
    _ = tips;
    _ = tip_input;
    _ = keyboard;
    _ = contrast;
    _ = reach;
    _ = way;
    _ = screen_rules;
    _ = typing;
    _ = @import("geist_metrics_writer.zig");
    _ = data_json;
    _ = data_source;
    _ = words;
    _ = letters;
    _ = conditions;
    _ = list_order;
    _ = scroll;
    _ = view;
    _ = kept;
    _ = look;
    _ = list_layout;
    _ = names;
    // The templates' own screens, as format fixtures (they are scene files).
    _ = @import("template_screens_tests.zig");
    _ = @import("flow_tests.zig");
}
