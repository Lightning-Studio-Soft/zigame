//! The ops contract's types for a game's input map, screens and their layout, art style and theme,
//! strings, the scene tree's tag colours, saved games.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");
const action_extras = @import("../../runtime/action_extras.zig");
const pad_settings = @import("../../runtime/pad_settings.zig");

const Entity = api.Entity;

// ─── The input map (docs/PROJECT_FORMAT.md → "Input map") ──────────────────

/// A digital action is down or up; an axis action carries `-1 … 1`.
pub const InputActionKind = enum { digital, axis };

/// One named action and everything bound to it. Free a list of these with
/// `Session.freeInputMap`.
pub const InputAction = struct {
    name: []const u8,
    kind: InputActionKind,
    /// SDL key names that push the action (or its positive end).
    keys: []const []const u8,
    /// Keys that push an axis action's negative end.
    negative_keys: []const []const u8,
    /// Mouse buttons, canonically `Mouse1`/`Mouse2`/`Mouse3`.
    mouse: []const []const u8,
    /// Gamepad buttons by position (`south`, `dpright`, `start`).
    buttons: []const []const u8,
    /// Buttons that push an axis action's negative end (a d-pad's other half).
    negative_buttons: []const []const u8,
    /// Gamepad and pointer axes; a leading `-` means "this end is negative".
    axes: []const []const u8,
    /// Below this an analogue source reads as nothing.
    dead_zone: f32,
    invert: bool,
    scale: f32,
    description: []const u8,
    /// What the action reads RIGHT NOW, so an `/input` sheet can show a
    /// binding lighting up while a person holds it.
    value: f32,
    /// When it counts and how far it goes: its trigger, combo, contexts and
    /// the shape of its stick; only what is not the default is there.
    extras: action_extras.Extras = .{},
};

/// One context of the input map (`input.contexts`, docs/PROJECT_FORMAT.md ->
/// "Contexts"). Free a list of these with `Session.freeInputContexts`.
pub const InputContextInfo = struct {
    name: []const u8,
    /// The higher one that is on has an input both want.
    priority: i16,
    /// It is on when play starts.
    on: bool,
    /// While it is on, every one of a lower priority is off.
    alone: bool,
    /// It is on while a screen has the input.
    menus: bool,
    /// It is on for player 1 right now.
    now: bool,
};

/// Declare or change one context; what is null stays as it is.
pub const InputContextChange = struct {
    name: []const u8,
    priority: ?i16 = null,
    on: ?bool = null,
    alone: ?bool = null,
    menus: ?bool = null,
};

/// Rebind one action in `project.json`. Every list is optional and REPLACES
/// that source's bindings when given, so "bind jump to the A button" leaves
/// the keyboard alone.
pub const SetInputMapRequest = struct {
    action: []const u8,
    kind: ?InputActionKind = null,
    keys: ?[]const []const u8 = null,
    negative_keys: ?[]const []const u8 = null,
    mouse: ?[]const []const u8 = null,
    buttons: ?[]const []const u8 = null,
    negative_buttons: ?[]const []const u8 = null,
    axes: ?[]const []const u8 = null,
    dead_zone: ?f32 = null,
    invert: ?bool = null,
    scale: ?f32 = null,
    description: ?[]const u8 = null,
    /// Delete the action instead of writing it.
    remove: bool = false,
    /// The project's rumble switch (`input.haptics`). With an empty `action`
    /// this is the whole request: only the switch is written.
    haptics: ?bool = null,
    /// How many people play at this machine (`input.local_players`, 1 to 8).
    /// With an empty `action` this is the whole request too.
    local_players: ?u8 = null,
    /// The join screen's switch (`input.join_screen`) and how many seats
    /// it waits for (`input.join_minimum`, 1 to 8); each a whole request too.
    join_screen: ?bool = null,
    join_minimum: ?u8 = null,
    /// One keyboard for several people (`input.keyboard_hands`): the prefix
    /// of each hand's actions (`p1_`, `p2_`), at most 4; empty keeps the
    /// keyboard whole. `hand_names` labels them on the join screen in the same
    /// order ("Left hand", "Right hand" when left out); alone it renames the
    /// hands there are. Each a whole request too.
    keyboard_hands: ?[]const []const u8 = null,
    hand_names: ?[]const []const u8 = null,
    /// What takes a seat on the join screen (`input.join_actions`), at most
    /// 8; empty puts the defaults back (`ui_accept`, `ui_join_start`: A,
    /// Start, Enter, Space, a click). A whole request too.
    join_actions: ?[]const []const u8 = null,
    /// Which actions a player of this game has (`input.controls`): what the
    /// controls page lists and a touch screen has a button for. Empty: every
    /// action again. A whole request too.
    controls: ?[]const []const u8 = null,
    /// When the action counts and how far it goes: a trigger, a combo, its
    /// contexts, a curve. What is null stays.
    extras: action_extras.Extras = .{},
    /// A context to declare or change, or with `remove` to delete. A whole
    /// request too.
    context: ?InputContextChange = null,
    /// What the project says of its controllers: a rumble pattern, what a lost
    /// one does, joining during play. A whole request too.
    pads: pad_settings.Change = .{},
};

// ─── Screens, the theme and the strings table (docs/UI.md) ─────────────────

/// One screen the game knows about: what the scene's `Screens` list says, plus
/// whether it is up right now. Free a list of these with `Session.freeScreens`.
pub const ScreenInfo = struct {
    /// `title`, `pause`, `hud`, `game_over`, or one the game invented.
    name: []const u8,
    /// The file behind it (`ui/title.json`).
    path: []const u8,
    /// It is up right now.
    shown: bool,
    /// It comes up when the scene starts.
    show_on_start: bool,
    /// While it is up, the game does not tick.
    pauses_world: bool,
    /// While it is up, the game's own actions are muted.
    captures_input: bool,
    /// The layer it is drawn in: `hud`, `window`, `screen`, `dialog` or
    /// `overlay`, back to front. Always a static name: nothing to free.
    layer: []const u8 = "screen",
    /// The name of the widget the focus is on, or "" (only while shown).
    focus: []const u8,
};

/// Show a screen by name.
pub const ShowScreenRequest = struct {
    name: []const u8,
    /// Hide it instead when it is already up (what the pause key does).
    toggle: bool = false,
};

/// Hide one; an empty name takes the front one down.
pub const HideScreenRequest = struct {
    name: []const u8 = "",
};

/// One laid-out widget: where it is in the window, and what it shows.
pub const ScreenWidget = struct {
    entity: Entity,
    /// The widget's component: `Panel`, `Bar`, `Image`, `Button`, `Text`, `List`
    /// or `Screen`; `Part` for a piece of one.
    kind: []const u8,
    /// Which piece: a list's `row`, its `header`, a `scroll_thumb`; "" for a
    /// widget. Always a static name: nothing to free.
    part: []const u8 = "",
    /// The row of a list it is in, counted from 1; 0 outside a list.
    row: u32 = 0,
    /// The entity's name.
    name: []const u8,
    /// The box, in the window's pixels, origin top-left.
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    /// What it draws, after `@key` and `{variable}` resolution.
    text: []const u8,
    /// What a slider, a tick box, tabs or a drop-down holds: a number, `true`, the value
    /// of the one that is chosen. "" for any other widget, and for nothing chosen.
    value: []const u8 = "",
    /// A `Bar`: how full it reads, 0…1, and how wide the filled part is.
    fill: f32,
    fill_w: f32,
    /// A `Button`: the focus is on it.
    focused: bool,
    /// Whether the keyboard and gamepad walk can reach it.
    focusable: bool,
    /// The corner radius it resolved to, in pixels (a theme's, or its own).
    radius: f32,
};

/// One thing the layout rules found wrong (docs/TESTING.md → "The UI dump and
/// lint"). The severity is `error` or `warning`.
pub const LayoutFinding = struct {
    /// `contained`, `overlap`, `clipped` or `hit_target`.
    rule: []const u8,
    severity: []const u8,
    /// The entity the finding is about.
    widget: []const u8,
    /// One sentence with the numbers in it.
    detail: []const u8,
};

/// One list of a screen: what it shows, and how much of it is in sight
/// (docs/UI.md -> "Lists").
pub const ScreenList = struct {
    /// The entity's name.
    name: []const u8,
    /// Where its rows come from, as the list says it.
    items: []const u8,
    /// How many rows there are; null when nothing has filled the table yet, and
    /// what is measured is its template, once.
    rows: ?u32,
    /// How many are left after its filter.
    shown: u32,
    /// The first and the last in sight, counted from 1; 0 for none.
    first: u32,
    last: u32,
    chosen: u32,
    /// The fields it is sorted by (`-price,name`); "" is the table's own order.
    sort: []const u8,
};

/// A screen measured for a window size. Free with `Session.freeScreenLayout`.
pub const ScreenLayout = struct {
    screen: []const u8,
    width: u32,
    height: u32,
    widgets: []ScreenWidget,
    lists: []ScreenList = &.{},
    findings: []LayoutFinding,
};

/// Lay a screen out for a window size, without showing it.
pub const ScreenLayoutRequest = struct {
    /// Which screen; empty means the front one that is up.
    screen: []const u8 = "",
    width: u32 = 1280,
    height: u32 = 720,
    /// Every row of a list that is in sight. They are alike, so without it only
    /// the first one is in `widgets`.
    detail: bool = false,
    /// In this language of the game (`de`), or `long`: its own lines, longer. Empty is
    /// the one it speaks now.
    language: []const u8 = "",
};

/// A window as it is written, `1280x720`; null for anything else.
pub fn windowSize(text: []const u8) ?[2]u32 {
    const cross = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    const size = [2]u32{
        std.fmt.parseInt(u32, text[0..cross], 10) catch return null,
        std.fmt.parseInt(u32, text[cross + 1 ..], 10) catch return null,
    };
    return if (size[0] == 0 or size[1] == 0) null else size;
}

/// Look at every screen of the game in every window and language, or at one of them
/// (docs/UI.md -> "Checking every screen").
pub const ScreenCheckRequest = struct {
    /// Which screen; empty means every one.
    screen: []const u8 = "",
    /// The windows, `{width, height}` each, at most 16. Empty means 800x600, 1920x1080,
    /// 3440x1440 and 3840x2160, and a phone held upright (390x844) for a game whose theme
    /// has a `min_width`.
    sizes: []const [2]u32 = &.{},
    /// One of the game's languages by its tag, or `long`. Empty means every one of them
    /// and `long`.
    language: []const u8 = "",
};

/// One thing that is wrong with a screen, and what to write instead.
pub const ScreenFault = struct {
    /// `contained`, `overlap`, `clipped`, `hit_target`, `contrast`, `letters`, `pad`,
    /// `dead_end` or `broken`. Always a static name, as `severity` is (`error` or `warning`).
    rule: []const u8 = "",
    severity: []const u8 = "",
    screen: []const u8 = "",
    file: []const u8 = "",
    /// The entity it is about, and how many more it is the same with.
    widget: []const u8 = "",
    others: u32 = 0,
    message: []const u8 = "",
    /// What to write, in the screen file's own words and pixels.
    fix: []const u8 = "",
    /// In which languages and windows (`in de, long at 800x600`); empty for all of them.
    where: []const u8 = "",
};

/// What `screen_check` looked at, and what it found. Free with `Session.freeScreenCheck`.
pub const ScreenCheck = struct {
    screens: []const []const u8 = &.{},
    sizes: []const [2]u32 = &.{},
    languages: []const []const u8 = &.{},
    faults: []ScreenFault = &.{},
    /// What could not be looked at, and why: a list that had no rows.
    notes: []const []const u8 = &.{},
};

/// `set_art_style`: the look the whole game is drawn in (docs/RENDERING.md →
/// "Art styles").
pub const SetArtStyleRequest = struct {
    /// A style's name (`project/art_styles.zig`'s `choice_names`): `realistic`,
    /// `low_poly`, `toon`, `anime`, `comic`, `pixel`, `painterly`, `retro`,
    /// or `none` for the engine's defaults.
    style: []const u8,
};

/// Write the project's theme: a whole preset, or one object of overrides.
pub const SetThemeRequest = struct {
    /// `clean`, `pixel` or `rounded`. Applied first when both are given.
    preset: ?[]const u8 = null,
    /// A `theme` object; only the keys it names change.
    json: ?[]const u8 = null,
    /// Fonts zigame bundles to copy into the project even when the theme
    /// names none of them: for a `Text` or `Label` that names one itself.
    /// (Every bundled face the theme and its styles name is copied anyway.)
    fonts: []const []const u8 = &.{},
};

/// One face a theme, a style, a `Text` or a `Label` can name (`list_fonts`).
pub const FontEntry = struct {
    pub const Kind = enum {
        /// `sans` or `mono`: always there.
        engine,
        /// The project's own file.
        project,
        /// One zigame ships (docs/ASSETS.md -> "Bundled fonts"): with a `path`
        /// once the project has its copy, else copied in when named.
        bundled,
    };
    name: []const u8,
    /// The file in the project; "" when the project has none.
    path: []const u8,
    /// What it looks like; "" for a project's own.
    look: []const u8,
    kind: Kind,
};

/// One line of `strings.json`, or of another language's table.
pub const StringEntry = struct {
    key: []const u8,
    /// Empty for a line another language does not have yet.
    value: []const u8,
};

/// One tag and the colour its chip is drawn in, in the editor's scene tree
/// (`project.json` → `editor.tag_colors`, docs/PROJECT_FORMAT.md). Free a list
/// with `Session.freeTagColors`.
pub const TagColor = struct {
    tag: []const u8,
    /// The saved spelling (`red`, `#c0c0c0`), or — unsaved — the palette name
    /// the tag's own name picks.
    color: []const u8,
    /// `#rrggbb`, lower case.
    hex: []const u8,
    /// A usable entry for this tag is in `project.json`.
    saved: bool,
    /// How many entities of the open scene carry the tag.
    entities: u32,
};

/// Pin (or unpin) the colour of one tag, project-wide.
pub const TagColorRequest = struct {
    /// The tag, exactly as a `Tag.value` spells it.
    tag: []const u8,
    /// A palette name (red, orange, yellow, green, teal, blue, purple, pink)
    /// or `#rrggbb`; null or `auto` goes back to the automatic colour.
    color: ?[]const u8 = null,
};

/// Write (or delete) one line of the strings table.
pub const SetStringRequest = struct {
    key: []const u8,
    value: []const u8 = "",
    /// Delete the key instead of writing it.
    remove: bool = false,
    /// Into the table of this language, `strings.<language>.json`, made when it is not
    /// there. Empty is the game's own.
    language: []const u8 = "",
};

// ─── Saved games (docs/PROJECT_FORMAT.md → "Saves") ────────────────────────

/// Write the game's state to a slot.
pub const SaveGameRequest = struct {
    /// The slot name: letters, digits, `.`, `-` and `_`, at most 48 bytes. It
    /// is a FILE name, so a path is refused rather than resolved.
    slot: []const u8,
};

/// One file in `saves/`, from its own contents. Free a list with
/// `Session.freeSaveList`.
pub const SaveSummary = struct {
    slot: []const u8,
    /// The scene the save was written from.
    scene: []const u8,
    /// Simulated seconds of play when it was written.
    playtime: f64,
    /// Entities the save carries.
    entities: u32,
    /// Game variables it carries.
    variables: u32,
    /// Size on disk.
    bytes: u64,
    /// Seconds since the epoch (the file's mtime), 0 when unknown. NOT in the
    /// file: a save's bytes are deterministic, so "when" comes from the
    /// filesystem.
    written_at: i64,
    /// Why the file could not be read, or "" when it is a good save. A damaged
    /// slot is LISTED with its reason — the point of the list is to see what is
    /// there, which is exactly what a slot picker needs.
    reason: []const u8,
};
