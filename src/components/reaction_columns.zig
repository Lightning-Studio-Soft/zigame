//! **What a reaction row's columns mean, per action** — the words the drawer's
//! row editor shows AND the table the
//! project's generated agent guide prints (`project/agent_recipes.zig`,
//! docs/PROJECT_FORMAT.md → "The agent guide").
//!
//! It lived in `editor/reactions_editor.zig` until the guide needed the same
//! answers; the editor re-exports every name here, so a person and the agent
//! read one source and the two can never disagree about what `target` holds
//! for `add_to_variable`. Pure: no dvui, no I/O, core tier.
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const Action = reactions.Action;
pub const Kind = event_bus.Kind;

/// What the `target` column holds for an action — which is what decides whether
/// the drawer draws a picker or a text field.
pub const TargetKind = enum {
    /// An entity by name; empty means "the entity this event is about".
    entity,
    /// A game variable declared by the scene's `Variables`.
    variable,
    /// `Component.field`, optionally prefixed `Name/`.
    component_field,
    /// `Component`, optionally prefixed `Name/`.
    component,
    /// A clip under `assets/`.
    sound,
    /// A scene file.
    scene,
    /// A save slot name; empty means `quick`.
    slot,
    /// A name the row invents for the event it emits.
    event_name,
    /// A screen in the scene's `Screens` list; empty means "the screen this
    /// row is on" (docs/UI.md). `quit_game` shares it and ignores what is
    /// typed: adding a kind for "no target at all" would cost the drawer a
    /// branch for one action.
    screen,
    /// No target at all: `rumble` shakes player 1's controller, and the row
    /// draws no target field rather than one whose text would be ignored.
    none,
    /// A level of the game's `Levels` list: its name, its number from 1,
    /// `next`, `current`, or empty to continue (docs/PROJECT_FORMAT.md ->
    /// "Levels and progression").
    level,
    /// A context of the input map (`input.contexts` in `project.json`).
    context,
};

/// What `target` is for this action.
///
/// ```zig
/// if (reaction_columns.targetKind(.load_scene) == .scene) …
/// ```
pub fn targetKind(action: Action) TargetKind {
    return switch (action) {
        // (Of a field on the screen: `targetLabel` says so.)
        .destroy, .show_text, .type_text, .type_key => .entity,
        .play_timeline, .stop_timeline, .skip_timeline, .start_talk, .stop_talk => .entity,
        .set_field => .component_field,
        .add_to_variable, .set_variable => .variable,
        .play_sound => .sound,
        .load_scene => .scene,
        .emit_event => .event_name,
        .enable, .disable => .component,
        .save_game, .load_game => .slot,
        .show_screen, .hide_screen, .toggle_screen, .quit_game => .screen,
        .rumble, .pad_light, .complete_level, .leave_level, .leave_game => .none,
        .start_level => .level,
        .host_game, .join_game, .ask => .event_name,
        .enter_context, .leave_context => .context,
        // A name of the project's own, typed like an event's.
        .cue, .start_quest => .event_name,
        // An effect's name, typed: `explosion`.
        .play_effect => .event_name,
    };
}

/// Whether an action types into a `TextField` of the screen its row is on.
pub fn typesInField(action: Action) bool {
    return action == .type_text or action == .type_key;
}

/// The label the target row shows, in the words of the action above it.
pub fn targetLabel(action: Action) []const u8 {
    if (action == .cue) return "Cue";
    if (typesInField(action)) return "Field";
    if (action == .ask) return "Name";
    if (action == .start_quest) return "Quest";
    if (action == .play_effect) return "Effect";
    return switch (targetKind(action)) {
        .entity => "Entity",
        .variable => "Variable",
        .component_field, .component => "Entity",
        .sound => "Sound",
        .scene => "Scene",
        .slot => "Slot",
        .screen => "Screen",
        .event_name => "Event",
        .level => "Level",
        .context => "Context",
        .none => "Target",
    };
}

/// What the `value` column holds — and `none` means the row has no value at
/// all, so the drawer draws no field rather than an empty one nobody can fill
/// in correctly.
pub const ValueKind = enum { none, number, text };

/// What `value` is for this action.
///
/// ```zig
/// if (reaction_columns.valueKind(row.do) != .none) drawValueRow();
/// ```
pub fn valueKind(action: Action) ValueKind {
    return switch (action) {
        .destroy, .enable, .disable, .save_game, .load_game => .none,
        .show_screen, .hide_screen, .toggle_screen, .quit_game => .none,
        .start_level, .complete_level, .leave_level, .leave_game => .none,
        .play_timeline, .stop_timeline, .skip_timeline, .start_talk, .stop_talk, .start_quest => .none,
        .add_to_variable, .play_sound, .emit_event => .number,
        // `low, high, seconds` is up to three numbers, so it is typed as text.
        .set_variable, .set_field, .show_text, .rumble, .pad_light, .host_game, .join_game, .type_text, .type_key, .ask => .text,
        // The player, 1 when empty.
        .enter_context, .leave_context => .number,
        // The effect's settings: `size=2 color=#ff8800`.
        .play_effect => .text,
        // The mode: empty or replace, additive, unload, swap.
        .load_scene => .text,
        // Whom it is about: empty (this entity) or other.
        .cue => .text,
    };
}

/// The label the value row shows.
pub fn valueLabel(action: Action) []const u8 {
    return switch (action) {
        .add_to_variable => "Amount",
        .play_sound => "Volume",
        .emit_event => "Number",
        .show_text, .type_text => "Text",
        .rumble => "Strength",
        .pad_light => "Colour",
        .load_scene => "Mode",
        .enter_context, .leave_context => "Player",
        .cue => "About",
        .type_key => "Key",
        .ask => "Question",
        .play_effect => "Settings",
        else => "Value",
    };
}

/// What an empty value field shows: the words that go in it, where they are
/// not obvious. `load_scene`'s empty value is a replace.
pub fn valuePlaceholder(action: Action) []const u8 {
    return switch (action) {
        .load_scene => "replace (or additive, unload, swap)",
        .pad_light => "#ff3300, 0.3 (empty: its own)",
        .enter_context, .leave_context => "(whose event it is)",
        .cue => "this entity (or other)",
        .type_key => "Backspace, Return, Clear, Done",
        .play_effect => "size=2 color=#ff8800",
        else => "",
    };
}

/// The action in a person's words, for the dropdown and for a caption:
/// `load_scene` is "load scene".
///
/// ```zig
/// try writer.writeAll(reaction_columns.actionLabel(.add_to_variable)); // "add to variable"
/// ```
pub fn actionLabel(action: Action) []const u8 {
    return switch (action) {
        .destroy => "destroy",
        .set_field => "set field",
        .add_to_variable => "add to variable",
        .set_variable => "set variable",
        .play_sound => "play sound",
        .show_text => "show text",
        .load_scene => "load scene",
        .emit_event => "emit event",
        .enable => "enable",
        .disable => "disable",
        .save_game => "save game",
        .load_game => "load game",
        .show_screen => "show screen",
        .hide_screen => "hide screen",
        .toggle_screen => "toggle screen",
        .quit_game => "quit game",
        .rumble => "rumble",
        .pad_light => "light the controller",
        .start_level => "start level",
        .complete_level => "complete level",
        .leave_level => "leave level",
        .host_game => "host game",
        .join_game => "join game",
        .leave_game => "leave game",
        .enter_context => "enter context",
        .leave_context => "leave context",
        .cue => "play cue",
        .type_text => "type text",
        .type_key => "type key",
        .ask => "ask",
        .play_timeline => "play time line",
        .stop_timeline => "stop time line",
        .skip_timeline => "skip time line",
        .start_talk => "start talk",
        .stop_talk => "stop talk",
        .start_quest => "start quest",
        .play_effect => "play effect",
    };
}

/// Every action's label, in declaration order — the `do` dropdown's entries.
pub const action_labels = blk: {
    const names = @typeInfo(Action).@"enum".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, 0..) |name, index| out[index] = actionLabel(@field(Action, name));
    break :blk out;
};

/// Every event kind's name, in declaration order — the `on` dropdown's entries.
pub const kind_labels = blk: {
    const names = @typeInfo(Kind).@"enum".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, 0..) |name, index| out[index] = name;
    break :blk out;
};

/// Whether the `event` column means anything for this trigger. `custom` matches
/// by name and `variable` filters by which variable; every other kind is the
/// event, so a name field under it would only ever narrow it to nothing.
///
/// ```zig
/// if (reaction_columns.wantsEventName(row.on)) drawEventRow();
/// ```
pub fn wantsEventName(on: Kind) bool {
    return on == .custom or on == .variable;
}

/// What the drawer says under an empty target the action needs — an invitation,
/// not an error, because a row being built is not a row that is wrong.
pub fn targetPlaceholder(action: Action) []const u8 {
    if (typesInField(action)) return "(the one typed in)";
    return switch (targetKind(action)) {
        .entity => "(this entity)",
        .variable => "coins",
        .component_field => "Component.field",
        .component => "Component",
        .sound => "assets/sounds/coin.wav",
        .scene => "scenes/win.json",
        .slot => "quick",
        .screen => "pause",
        .event_name => "gate:reached",
        .level => "next",
        .context => "driving",
        // `rumble` shakes player 1's pad; the level actions act on the level
        // being played.
        .none => if (action == .rumble or action == .pad_light) "(player 1)" else "(this level)",
    };
}
