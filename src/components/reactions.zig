//! **Reactions — a small event table, not a graph**.
//!
//! Any behaviour component can carry a `reactions` row table: a list of
//! `{ on, event, do, target, value }` rows, serialised in the scene file as
//! plain JSON, drawn in the drawer as two dropdowns and a value, and validated
//! by `zigame check`. Four columns and a value cover the whole of "when this
//! happens, do that" — and a script that needs more subscribes to the same
//! events with `zigame.on`, so the model never has to be left.
//!
//! The runner is generic over the registry: **any** component with a row table
//! called `reactions` takes part, so a component added tomorrow reacts with no
//! code here. Rows on the entity the event is ABOUT are the ones that run, in
//! registry order and then row order, which is what makes two runs of the same
//! game agree on their digest.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const event_bus = @import("event_bus.zig");
const variables = @import("variables.zig");
const label_mod = @import("label.zig");
const math = @import("../math/vec.zig");
const screen_mod = @import("screen.zig");
const input_context = @import("input_context.zig");
const text_mod = @import("text.zig");
const volume_mod = @import("volume.zig");
const quest_control = @import("../story/quest_control.zig");
const talk_control = @import("../story/talk_control.zig");
const timeline_control = @import("../story/timeline_control.zig");
const log = @import("../util/log.zig").scoped(.reactions);

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const Event = event_bus.Event;
pub const Kind = event_bus.Kind;
pub const Bus = event_bus.Bus;

/// The JSON key (and field name) every reaction table uses. The runner finds
/// tables by this name, so a component opts in by spelling it.
pub const table_name = "reactions";
/// The row field that says what a row does.
pub const action_field = "do";

/// Longest custom event name a row filters on.
pub const max_event_len: usize = 23;
/// Longest target a row names (`Coins/Label.text`, `assets/coin.wav`).
pub const max_target_len: usize = 47;
/// Longest value a row carries, as text.
pub const max_value_len: usize = 127;
/// Longest line a row says in a label or a `Text`, its values in it: what a `Text` holds.
const max_line_len = @import("ui_common.zig").max_text_len;
/// Longest question an `ask` row asks, its values in it.
pub const max_question_len: usize = 511;
/// How many rows one component may carry. Four is a table, not a graph; a
/// behaviour that needs more is a script.
pub const capacity: usize = 4;

/// What a row does when its event happens.
pub const Action = enum(u8) {
    /// Destroy the source entity, or the entity `target` names.
    destroy = 0,
    /// Write one component field: `target` is `Component.field` (or
    /// `Name/Component.field`), `value` is the new value as text.
    set_field = 1,
    /// Add `value` to the variable `target` names.
    add_to_variable = 2,
    /// Set the variable `target` names to `value` (a number if it reads as one).
    set_variable = 3,
    /// Play a sound file once: `target` is the clip, `value` an optional volume.
    play_sound = 4,
    /// Put `value` in the `Label` of the entity `target` names.
    show_text = 5,
    /// Open a scene: `target` is the scene file, `value` how: empty or
    /// `replace` replaces everything, `additive` loads it under the scenes
    /// already loaded, `unload` takes it out, `swap` loads it additively and
    /// unloads the scene this row's entity is in.
    load_scene = 6,
    /// Emit an event called `target`, delivered next frame.
    emit_event = 7,
    /// Turn a component on: `target` is `Component` (or `Name/Component`).
    enable = 8,
    /// Turn a component off.
    disable = 9,
    /// Write the game to a save slot: `target` is the slot name (empty is
    /// `quick`). docs/PROJECT_FORMAT.md -> "Saves".
    save_game = 10,
    /// Read a save slot back.
    load_game = 11,
    /// Show a screen: `target` is its name in the scene's `Screens` list
    /// (docs/UI.md). Performed after the frame, like a scene load.
    show_screen = 12,
    /// Hide one; an empty `target` means the screen the row is on.
    hide_screen = 13,
    /// Show it if it is hidden, hide it if it is up.
    toggle_screen = 14,
    /// Close the game (a title screen's Quit). The host decides what that
    /// means: `zigame run` closes its window, the editor stops play.
    quit_game = 15,
    /// Shake player 1's controller: `value` is `low, high, seconds` — one
    /// number drives both motors, and missing ones default (0.5, 0.25 s).
    /// `target` is unused. Output only, and a `rumble` row in the event trace
    /// whether or not a pad is there (docs/PROJECT_FORMAT.md -> "Rumble").
    rumble = 16,
    /// Start a level of the game's `Levels` list (docs/PROJECT_FORMAT.md ->
    /// "Levels and progression"): `target` is its name, its number from 1,
    /// `next`, `current` (play it again) or empty — continue, the first level
    /// not yet completed. The level being played is unloaded, the new one
    /// loaded under the start scene, the menus come down and the HUD goes up.
    /// Performed after the frame, like a scene load.
    start_level = 17,
    /// The level being played is won: the player's progress records it (best
    /// time, best score) and opens the next, and the complete screen comes up.
    /// `target` is unused.
    complete_level = 18,
    /// Leave the level being played for the menu: it is unloaded, every screen
    /// comes down and the menu screen goes up. `target` is unused.
    leave_level = 19,
    /// Host a multiplayer match over UDP: `target` is the port (empty: 4242),
    /// `value` is optional `model[,players]` (e.g. `state_sync,2`).
    host_game = 20,
    /// Join a multiplayer match over UDP: `target` is `host:port`, `value` is
    /// optional sync model (`state_sync`, `rollback`, `lockstep`).
    join_game = 21,
    /// Leave the live multiplayer match and return to local play.
    leave_game = 22,
    /// Turn a context of the input map on (docs/PROJECT_FORMAT.md ->
    /// "Contexts"): `target` is its name, `value` the player, 1 when empty and
    /// neither entity of the event is a player's (`PlayerSlot`).
    enter_context = 23,
    /// Turn it off again.
    leave_context = 24,
    /// The light of the controller a rumble would shake: `value` is a colour,
    /// `#ff3300`, or one that is over in a moment, `#ff3300, 0.3`; empty is
    /// back to the player's own. `target` is unused (docs/PROJECT_FORMAT.md ->
    /// "The light").
    pad_light = 25,
    /// Play a cue (docs/NETWORKING.md -> "Cues"): `target` is its name, or the
    /// path of a sound, a prefab or an effect file; `value` whom it is about: empty, this
    /// row's entity, or `other`, whoever the event is about besides. In a
    /// match every machine that should see it plays it.
    cue = 26,
    /// Type `value` into a text field of this screen: the one `target` names, or
    /// the one that is typed in (docs/UI.md -> "Typing"). Ten buttons with such a
    /// row are the keypad of a door.
    type_text = 27,
    /// Press a key of a keyboard in that field: `value` is `Backspace`, `Delete`,
    /// `Return`, `Left`, `Right`, `Home`, `End`, `Clear` or `Done`.
    type_key = 28,
    /// Ask the player the question in `value`, over everything else (docs/UI.md -> "Menus
    /// and questions"). The answer comes back as the event `yes` or `no` about whoever
    /// carries this row, with `target` as its name.
    ask = 29,
    /// Play a time line (docs/STORY.md): `target` is the name of its entity or
    /// of its file (`intro` is `timelines/intro.timeline.json`); empty is this
    /// entity's own. A paused one goes on, and one that plays is left alone.
    play_timeline = 30,
    /// Take a time line off, named the same way: its camera, screens and sounds
    /// go, and what its keys set stays.
    stop_timeline = 31,
    /// Skip a time line, named the same way: its rest is played unseen.
    skip_timeline = 32,
    /// Start a conversation (docs/STORY.md): `target` is the name of whoever has
    /// it or of its file (`gate` is `talks/gate.talk.json`); empty is this
    /// entity's own. One that is spoken already goes on.
    start_talk = 33,
    /// End a conversation where it is, named the same way.
    stop_talk = 34,
    /// Start a quest (docs/STORY.md): `target` is its file's name (`harbour` is
    /// `quests/harbour.quest.json`). One that is on, or over, stays as it is.
    start_quest = 35,
    /// Play an effect where this row's entity is (docs/EFFECTS.md): `target`
    /// is its name (`explosion`), `value` its settings (`size=2 color=#ff8800`).
    /// An empty `target` starts the entity's own `Effect` component again.
    /// Numbered by its place: one more than the action above it.
    play_effect,
};

/// Whether a row that does this names a component in its `target`.
pub fn namesComponent(action: Action) bool {
    return switch (action) {
        .set_field, .enable, .disable => true,
        else => false,
    };
}

/// Longest host/port address a `host_game` / `join_game` reaction carries.
pub const max_net_target: usize = 63;

/// One multiplayer session request raised by a reaction row (a menu button).
pub const NetRequest = struct {
    pub const Verb = enum { none, host, join, leave };

    verb: Verb = .none,
    target: [max_net_target + 1]u8 = @splat(0),
    target_len: u8 = 0,
    value: [max_net_target + 1]u8 = @splat(0),
    value_len: u8 = 0,

    pub fn getTarget(self: *const NetRequest) []const u8 {
        return self.target[0..self.target_len];
    }

    pub fn getValue(self: *const NetRequest) []const u8 {
        return self.value[0..self.value_len];
    }

    pub fn init(verb: Verb, target: []const u8, value: []const u8) NetRequest {
        var req = NetRequest{ .verb = verb };
        const tlen = @min(target.len, max_net_target);
        @memcpy(req.target[0..tlen], target[0..tlen]);
        req.target_len = @intCast(tlen);
        const vlen = @min(value.len, max_net_target);
        @memcpy(req.value[0..vlen], value[0..vlen]);
        req.value_len = @intCast(vlen);
        return req;
    }
};

/// Longest level target a `start_level` row can ask for (a level's name).
pub const max_level_target: usize = 31;

/// How many level changes one drain may ask for: a button pressing one is the
/// whole of it; two leaves room for a row and a script in the same frame.
pub const max_level_requests: usize = 2;

/// One `start_level` / `complete_level` / `leave_level` a row or a script
/// asked for. The host performs it after the frame: a start loads and unloads
/// scenes, and a world cannot change while it is being walked.
pub const LevelRequest = struct {
    pub const Verb = enum { start, complete, leave };

    verb: Verb = .start,
    target: [max_level_target + 1]u8 = @splat(0),
    target_len: u8 = 0,

    pub fn getTarget(self: *const LevelRequest) []const u8 {
        return self.target[0..self.target_len];
    }

    /// A request; a target longer than `max_level_target` is cut (it names no
    /// level then, and the host says so).
    pub fn init(verb: Verb, target: []const u8) LevelRequest {
        var request = LevelRequest{ .verb = verb };
        const room = @min(target.len, max_level_target);
        @memcpy(request.target[0..room], target[0..room]);
        request.target_len = @intCast(room);
        return request;
    }
};

/// Longest screen name a row can ask for.
pub const max_screen_len: usize = 31;

/// How many screen changes one drain may ask for. Four is a menu pressing a
/// button; more than that is a script.
pub const max_screen_requests: usize = 4;

/// One `show_screen` / `hide_screen` / `toggle_screen` a row asked for. The
/// host performs it after the tick, exactly like a scene load: a screen brings
/// entities in and out, and a world cannot be changed while it is being walked.
pub const ScreenRequest = struct {
    /// Named `Verb`, not `Kind`: this file already means the event bus's
    /// `Kind` by that word, and Zig calls the collision what it is.
    pub const Verb = enum { show, hide, toggle };

    kind: Verb = .show,
    name: [max_screen_len + 1]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn getName(self: *const ScreenRequest) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// One row of the table.
pub const Row = struct {
    /// Which event runs this row.
    on: Kind = .enter,
    /// For `custom`, the event name to match; for `variable`, which variable
    /// (empty matches any).
    event: [max_event_len + 1]u8 = @splat(0),
    event_len: u8 = 0,
    /// What to do.
    do: Action = .destroy,
    /// What it acts on (see each action).
    target: [max_target_len + 1]u8 = @splat(0),
    target_len: u8 = 0,
    /// The value, as text; parsed per the field or variable it is written to.
    value: [max_value_len + 1]u8 = @splat(0),
    value_len: u8 = 0,

    pub fn getEvent(self: *const Row) []const u8 {
        return self.event[0..self.event_len];
    }

    pub fn getTarget(self: *const Row) []const u8 {
        return self.target[0..self.target_len];
    }

    pub fn getValue(self: *const Row) []const u8 {
        return self.value[0..self.value_len];
    }

    /// Whether this row runs for `event`.
    pub fn matches(self: *const Row, event: *const Event) bool {
        if (self.on != event.kind) return false;
        const filter = self.getEvent();
        if (filter.len == 0) return true;
        return std.mem.eql(u8, filter, event.topic());
    }
};

const row_fields = [_]FieldDescriptor{
    .{ .name = "on", .display_name = "On", .field_type = .enum_field, .tooltip = "Which event runs this row: enter, exit, stay, hit, timer, death, collect, variable or custom; on a screen click, focus, select, activate, change, submit, link, menu, yes or no." },
    .{ .name = "event", .display_name = "Event", .field_type = .string, .len_field = "event_len", .tooltip = "For custom, the event name to match; for variable, which variable. Empty matches any." },
    .{ .name = "do", .display_name = "Do", .field_type = .enum_field, .tooltip = "What happens: destroy, set_field, add_to_variable, set_variable, play_sound, show_text, load_scene, emit_event, enable, disable, save_game, load_game, the screen actions, ask (yes or no), quit_game, rumble, start_level, complete_level, leave_level, cue or play_effect." },
    .{ .name = "target", .display_name = "Target", .field_type = .string, .len_field = "target_len", .names = .reaction_target, .tooltip = "What it acts on: a variable name, Component.field, an entity name, a clip or a scene path. Empty means this entity." },
    .{ .name = "value", .display_name = "Value", .field_type = .string, .len_field = "value_len", .names = .reaction_value, .tooltip = "The value, as text: a number, true/false, a word or an enum variant." },
};

/// The row table every behaviour component declares. `Timer`, `Lifetime`,
/// `Trigger` and `Collectible` all use exactly this, so the drawer and the
/// schema describe reactions once.
pub const rows_descriptor = RowsDescriptor{
    .name = table_name,
    .display_name = "Reactions",
    .row_name = "Reaction",
    .count_field = "reaction_count",
    .fields = &row_fields,
    .tooltip = "When this happens, do that: at most 4 rows, run in order.",
};

/// The row table as a component declares it (`&reactions.tableFor()`).
pub fn tableFor() [1]RowsDescriptor {
    return .{rows_descriptor};
}

// ─── Running them ──────────────────────────────────────────────────────────

/// Longest scene path a `load_scene` reaction can ask for.
pub const max_scene_path: usize = 127;

/// What a scene request does with the scenes already loaded (docs/PROJECT_FORMAT.md -> "Several scenes at once").
pub const SceneMode = enum(u8) {
    /// Everything goes; this scene comes in. Stops play, like every load did.
    replace = 0,
    /// This scene joins the loaded ones. Play goes on.
    additive = 1,
    /// This loaded scene goes. Play goes on.
    unload = 2,
    /// This scene joins, and the scene the ASKING entity is in goes: a door
    /// from one level to the next under a persistent scene.
    swap = 3,
};

/// The `value` a `load_scene` row carries, read as a mode: empty is
/// `replace`; anything that is not one of the four is null (and `check`
/// refuses it).
pub fn parseSceneMode(text: []const u8) ?SceneMode {
    if (text.len == 0) return .replace;
    return std.meta.stringToEnum(SceneMode, text);
}

/// How many scene changes one frame may ask for: a door is two (load the
/// next level, unload this one), and a script might queue a third.
pub const max_scene_requests: usize = 4;

/// One scene change a row, a `SceneLoader` or a script asked for. Performed
/// by the host after the frame, in the order asked.
pub const SceneRequest = struct {
    path: [max_scene_path + 1]u8 = @splat(0),
    path_len: u8 = 0,
    mode: SceneMode = .replace,
    /// For `swap`: the entity whose scene is unloaded (the door). Null for a
    /// row on a SCREEN, whose widgets belong to no game scene.
    source: Entity = sparse_set.null_entity,
    /// Seconds the picture takes to come back once the change is made; 0 is
    /// no fade in (a `SceneLoader` sets it).
    fade_in: f32 = 0,
    /// The colour faded from, RGBA 0..1.
    fade_color: [4]f32 = .{ 0, 0, 0, 1 },

    pub fn getPath(self: *const SceneRequest) []const u8 {
        return self.path[0..self.path_len];
    }

    /// A request for `path` (null when it is empty or too long).
    pub fn init(path: []const u8, mode: SceneMode) ?SceneRequest {
        if (path.len == 0 or path.len > max_scene_path) return null;
        var request = SceneRequest{ .mode = mode };
        @memcpy(request.path[0..path.len], path);
        request.path_len = @intCast(path.len);
        return request;
    }
};

/// Longest save slot a `save_game` / `load_game` reaction can ask for.
pub const max_slot_len: usize = 48;

/// The save a reaction row or a `SaveTrigger` asked for this frame.
pub const SaveRequest = struct {
    slot: []const u8,
    /// True for `load_game`: the world is replaced, so it must wait for the
    /// end of the frame exactly like a scene load.
    load: bool,
};

/// A fire-and-forget sound, the way the Session already exposes one
/// (`ops.playSound`). Null in a session with no audio engine.
pub const Sound = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, clip: []const u8, volume: f32) void,
};

/// **A cue**, the way the Session plays one (`cue_ops.playRow`): by name, about
/// an entity of the game or about nobody.
pub const CueHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, name: []const u8, entity: ?Entity) void,
};

/// **A controller rumble**, the way the Session exposes one (`ops.rumble`):
/// the row's entity — with the world it lives in, which is a SCREEN's for a
/// Button's row — and its `value` text, which the host parses
/// (`runtime/haptics.zig`). A hook for the same reason `Sound` is one: the
/// device belongs to the host. Null in a context with no session.
pub const RumbleHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, world: *const World, entity: Entity, value: []const u8) void,
};

/// Play an effect for a `play_effect` row (`ops/effect_ops.zig`). A hook for
/// the same reason `Sound` is one. Null in a context with no session.
pub const EffectHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, world: *World, entity: Entity, name: []const u8, settings: []const u8) void,
};

/// Types into a `TextField` of the screen whose world it is: a text, or a key by its name.
pub const TypeHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, world: *World, target: []const u8, value: []const u8, is_key: bool) void,
};

/// Asks the player what an `ask` row says, about `source` (and `row` of its list). The
/// name is the question's own, for whoever waits for the answer. Null where nobody is
/// asked.
pub const AskHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, world: *World, source: Entity, row: u32, name: []const u8, question: []const u8) void,
};

/// Told when a `Music` track starts (a new one, or a crossfade to another),
/// so the host can write the `audio_play` row a play test counts — music
/// is what a game sounds like most of the time, and nothing else says it
/// played. Null in a context with no session.
pub const MusicStarted = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, world: *const World, entity: Entity, track: []const u8, bus: []const u8) void,
};

/// Driving a character: the two calls a `PlayerController` makes into the
/// simulation, as function pointers the host fills in.
pub const Physics = struct {
    ctx: *anyopaque,
    /// Walk at this horizontal velocity, m/s (the y lane is ignored).
    move: *const fn (ctx: *anyopaque, entity: Entity, velocity: [4]f32) bool,
    /// SET the upward speed, m/s, on the next step.
    jump: *const fn (ctx: *anyopaque, entity: Entity, speed: f32) bool,
    /// **The first static wall on the line from `from` to `to`**, as the
    /// share of the way along it (0 … 1), or null when the line is clear —
    /// what a `FollowCamera` pulls in against (`PhysicsWorld.castStatic`):
    /// static, solid bodies only, none of the entities in `ignore`, none
    /// narrower than `min_width` metres on both x and z. Optional: a host
    /// without it never pulls a camera in.
    cast_static: ?*const fn (ctx: *anyopaque, from: [4]f32, to: [4]f32, ignore: []const Entity, min_width: f32) ?f32 = null,
    /// Magnitude of downward gravity in m/s² (defaults to 9.81 when no physics
    /// world is attached). Read by `PlayerController` so jump height honors custom gravity.
    gravity: f32 = 9.81,
};

/// **The project's strings table**, as one lookup. A hook rather than an
/// import for the same reason input is: the table belongs to the project layer
/// and the components tier must not depend on it. A session without one leaves
/// every `@key` line drawn exactly as it was written, which is what makes the
/// table optional (docs/UI.md -> "The strings table").
pub const Strings = struct {
    ctx: *anyopaque,
    lookup: *const fn (ctx: *anyopaque, key: []const u8) ?[]const u8,
};

/// "Is this action down right now?" — the one question a behaviour asks of
/// input. It is a hook rather than an import because the input snapshot belongs
/// to the script runtime and the components tier must not depend on it; the
/// host wires it up in one line, and a session without input answers false to
/// everything (so a `Shooter` in a headless test simply never fires).
pub const Input = struct {
    ctx: *anyopaque,
    down: *const fn (ctx: *anyopaque, action: []const u8) bool,
    /// The action's value: 0 or 1 for a digital one, `-1 … 1` for an axis. It
    /// is what makes a stick analogue all the way to the character.
    value: *const fn (ctx: *anyopaque, action: []const u8) f32,
    /// Optional per-player-slot input readers (1-based `PlayerSlot.slot`).
    /// When null, `actionDownFor` / `actionValueFor` fall back to `down` / `value`.
    down_slot: ?*const fn (ctx: *anyopaque, slot: u8, action: []const u8) bool = null,
    value_slot: ?*const fn (ctx: *anyopaque, slot: u8, action: []const u8) f32 = null,
    /// Whether the project has an action by this name at all. Null: nothing is
    /// known to be bound (`actionBound`).
    bound: ?*const fn (ctx: *anyopaque, action: []const u8) bool = null,
};

/// Whoever knows what an event was about in more words than the event carries: a
/// screen, whose list knows the row `{item.id}` is of (docs/UI.md -> "The events,
/// and the reaction rows").
pub const Filler = struct {
    ctx: *anyopaque,
    /// `line` with what it knows in place, written into `buffer`; the rest as it
    /// is. `is_line`: it goes where names are looked up again, so a `{` in a value
    /// is written `{{`.
    call: *const fn (ctx: *anyopaque, event: *const Event, line: []const u8, is_line: bool, buffer: []u8) []const u8,
    /// The same of what a row says to the player, where a `@key` stands for a line of the
    /// game's strings: that line has values of the row's in it too.
    say: *const fn (ctx: *anyopaque, event: *const Event, line: []const u8, is_line: bool, buffer: []u8) []const u8,

    /// The row with its `target` and `value` filled in. What it says to the player is what
    /// comes back: that may be longer than a row's own value, so it stands in `room`.
    fn fill(self: Filler, event: *const Event, row: *Row, room: *[max_question_len]u8) []const u8 {
        var buffer: [max_value_len + 1]u8 = undefined;
        if (std.mem.indexOfScalar(u8, row.getTarget(), '{') != null) {
            const target = self.call(self.ctx, event, row.getTarget(), false, buffer[0..max_target_len]);
            row.target_len = @intCast(target.len);
            @memcpy(row.target[0..target.len], target);
        }
        if (row.do == .ask) return self.say(self.ctx, event, row.getValue(), false, room);
        if (isLine(row)) return self.say(self.ctx, event, row.getValue(), true, room[0..max_line_len]);
        if (std.mem.indexOfScalar(u8, row.getValue(), '{') != null) {
            const value = self.call(self.ctx, event, row.getValue(), false, buffer[0..max_value_len]);
            row.value_len = @intCast(value.len);
            @memcpy(row.value[0..value.len], value);
        }
        return row.getValue();
    }

    /// Whether what a row says is shown where names are looked up again, a Text or a label.
    pub fn isLine(row: *const Row) bool {
        const target = row.getTarget();
        return row.do == .show_text or (row.do == .set_field and
            (std.mem.endsWith(u8, target, ".text") or std.mem.endsWith(u8, target, ".label")));
    }
};

/// Everything a reaction may reach. The host fills it in once per tick; nothing
/// here knows about the ops layer, the audio engine or the event trace.
pub const Context = struct {
    world: *World,
    registry: *const ComponentRegistry,
    bus: *Bus,
    /// Where `load_scene` rows and `SceneLoader`s leave their requests, in
    /// the order asked. The host performs them AFTER the tick: a world cannot
    /// be changed while it is being walked, and a replace resets play, the
    /// harness and the scripts.
    scene_requests: [max_scene_requests]SceneRequest = @splat(.{}),
    scene_request_count: u8 = 0,
    /// Optional: play a sound.
    sound: ?Sound = null,
    /// Optional: shake the controller (a `rumble` row).
    rumble: ?RumbleHook = null,
    /// Optional: its light (a `pad_light` row).
    pad_light: ?RumbleHook = null,
    /// Optional: play a cue (a `cue` row).
    cue: ?CueHook = null,
    /// Optional: type into a field (`type_text`, `type_key`). A screen's rows
    /// have it.
    typist: ?TypeHook = null,
    /// Optional: asks the player a question (`ask`).
    asker: ?AskHook = null,
    /// Optional: play an effect (a `play_effect` row).
    effect: ?EffectHook = null,
    /// Optional: a `Music` track started (the trace's `audio_play` row).
    music_started: ?MusicStarted = null,
    /// Optional: which input actions are down (`Shooter`, `Switch`).
    input: ?Input = null,
    /// Optional: every drained event, for the trace and the Lua bus.
    watch: ?event_bus.Watch = null,
    /// Optional: what an event was about, for the rows that ask (`{item.id}`).
    fill: ?Filler = null,
    /// Optional: what `@key` in a `Label` means.
    strings: ?Strings = null,
    /// Optional: the button `{action:jump}` in a `Label` shows.
    prompts: ?@import("label.zig").Prompts = null,
    /// Optional: drive a `CharacterBody` (`PlayerController`). A hook rather
    /// than an import because the simulation belongs to the physics layer and
    /// the components tier must not depend on it; a session with no physics
    /// answers false and the controller simply does nothing.
    physics: ?Physics = null,
    /// **The game's world, when these reactions are a SCREEN's.** A screen is
    /// its own scene, so `ctx.world` is the screen; a row that adds to a
    /// variable means the GAME's, and one that names an entity the screen
    /// does not have finds it here (`resolveTarget`, docs/UI.md). Null for
    /// the game's own reactions, where `world` is already the game.
    game: ?*World = null,
    /// The game's bus, for the same reason: a variable a button changed has to
    /// reach the game's `variable` rows and the event trace, not the screen's
    /// own queue. Delivered at the start of the game's next frame.
    game_bus: ?*Bus = null,
    /// The name a screen is up by, when these are its reactions: what a row that names no
    /// screen means. Its file need not say it.
    own_screen: []const u8 = "",
    /// Given while `game` is the world of a match that has to be the same on every machine:
    /// a screen is one player's alone, so its rows leave that world as it is. Whether that
    /// has been said.
    match_told: ?*bool = null,
    /// What a `show_screen` / `hide_screen` / `toggle_screen` row asked for.
    screen_requests: [max_screen_requests]ScreenRequest = @splat(.{}),
    screen_request_count: u8 = 0,
    /// A `quit_game` row ran. The host decides what closing means.
    quit_requested: bool = false,
    /// Optional multiplayer session request (`host_game` / `join_game` / `leave_game`).
    net_request: NetRequest = .{},
    /// Optional prefab instantiation hook for `Spawner.prefab_path`.
    spawn_prefab: ?SpawnPrefab = null,
    /// `behaviours.beforePhysics` already ran this frame: the bus is open and
    /// every `Mover` that moves things has moved, so `behaviours.tick` does
    /// neither again (docs/PHYSICS.md -> "Moving platforms").
    moved_before_physics: bool = false,
    /// Where a `save_game` / `load_game` reaction leaves its slot. The host
    /// performs it AFTER the tick: writing is file I/O and loading replaces
    /// entities, so neither may happen while the world is being walked.
    save_slot: [max_slot_len + 1]u8 = @splat(0),
    save_slot_len: u8 = 0,
    save_is_load: bool = false,
    /// What `start_level` / `complete_level` / `leave_level` rows asked for,
    /// in order. The host performs them after the frame.
    level_requests: [max_level_requests]LevelRequest = @splat(.{}),
    level_request_count: u8 = 0,
    /// Optional: a state-sync match, where what a client's player does starts
    /// as an action (docs/NETWORKING.md -> "Predicted actions"). Null: it just
    /// happens, here.
    actions: ?Actions = null,
    /// Optional: a state-sync host whose project judges a player's blow where
    /// that player saw the others (docs/NETWORKING.md -> "Fair hits"). Null:
    /// everyone is met where they are.
    judges: ?Judges = null,

    /// What strikes, and where.
    pub const Blow = struct {
        /// The shot or the blade itself, which never meets itself.
        entity: Entity,
        /// Whose it is: who fired the shot; the blade's own entity.
        striker: Entity,
        box: volume_mod.Box,
        /// The `Tag` it is for, "" for anyone.
        tag: []const u8,
        /// Where it comes from: what stands between is cover.
        from: math.Vec,
        /// A shot in flight, rather than a blade.
        flies: bool,
    };

    pub const Judges = struct {
        ctx: *anyopaque,
        /// Fill `out` with who stands in the blow's box as its player saw it;
        /// null when it is no player's, or there is nothing to look back to.
        meet: *const fn (ctx: *anyopaque, blow: *const Blow, out: []Entity) ?usize,
    };

    /// **Whom a blow meets**: who stands in its box, where its player saw them
    /// when the host looks back for it, else where they are. How many.
    pub fn meet(self: *const Context, blow: *const Blow, out: []Entity) usize {
        if (self.judges) |judges| {
            if (judges.meet(judges.ctx, blow, out)) |count| return count;
        }
        return volume_mod.gather(self.world, blow.box, blow.tag, blow.entity, out);
    }

    pub const Actions = struct {
        /// What a rule of the host's does for a client's player from their
        /// keys and their place, and that player's own machine asks for.
        pub const What = enum {
            /// A `Shooter`'s shot.
            shot,
            /// A `Switch` pulled, once each time its key goes down.
            pull,
            /// A `Switch` stepped on.
            step,
            /// A `Collectible` taken.
            take,
        };

        ctx: *anyopaque,
        /// This machine is the host: its rules decide. A client's work what is
        /// its own; what its player touches of the host's is asked for.
        decides: bool,
        /// Whether a client's world has `component` of `entity` only for what
        /// the snapshots say of it: a lever's `state`, a nest's `count`.
        shows: *const fn (ctx: *anyopaque, entity: Entity, component: []const u8) bool,
        /// Whether what `entity`'s player does starts as an action.
        asks: *const fn (ctx: *anyopaque, entity: Entity) bool,
        /// Start one of `entity`'s player's; `data` is what else its handler
        /// needs, as JSON.
        start: *const fn (ctx: *anyopaque, name: []const u8, entity: Entity, target: Entity, data: []const u8) void,
        /// Whether a rule here is to do `what` with `thing` now for `entity`'s
        /// player: not when an action of theirs did the same already, or is
        /// about to (`net/done_once.zig`).
        is_to_do: *const fn (ctx: *anyopaque, what: What, entity: Entity, thing: Entity) bool,
        /// It did, and `made` came of it.
        did: *const fn (ctx: *anyopaque, what: What, entity: Entity, thing: Entity, made: ?Entity) void,
        /// Whether the picture of a shot ends at `entity`, whose `Health` is
        /// the host's to know.
        lands: *const fn (ctx: *anyopaque, entity: Entity) bool,
    };

    /// Whether what `entity`'s player does starts as an action.
    pub fn asks(self: *const Context, entity: Entity) bool {
        const hook = self.actions orelse return false;
        return hook.asks(hook.ctx, entity);
    }

    /// Start an action of `entity`'s player about `target`, where `asks` says
    /// that is how it goes: `name` is an engine handler's
    /// (`ops/action_handlers.zig`), `data` what else it needs, as JSON (160
    /// bytes at most).
    pub fn act(self: *const Context, name: []const u8, entity: Entity, target: Entity, data: []const u8) void {
        const hook = self.actions orelse return;
        hook.start(hook.ctx, name, entity, target, data);
    }

    /// **Whether a rule of this machine's is to do `what` with `thing` now**
    /// for `entity`'s player. Always, but where a client's action may have
    /// done it, or be about to.
    pub fn isToDo(self: *const Context, what: Actions.What, entity: Entity, thing: Entity) bool {
        const hook = self.actions orelse return true;
        return hook.is_to_do(hook.ctx, what, entity, thing);
    }

    /// It did, and `made` came of it: what an action for the same finds.
    pub fn did(self: *const Context, what: Actions.What, entity: Entity, thing: Entity, made: ?Entity) void {
        const hook = self.actions orelse return;
        hook.did(hook.ctx, what, entity, thing, made);
    }

    /// Whether another machine decides what happens in this world.
    pub fn onlyShows(self: *const Context) bool {
        const hook = self.actions orelse return false;
        return !hook.decides;
    }

    /// Whether another machine works `entity`'s `component`, and it is here
    /// for what is seen of it: this one fires no shot with it, makes no copy,
    /// turns no lever, takes no coin, strikes nobody and moves nothing.
    pub fn showsOnly(self: *const Context, entity: Entity, component: []const u8) bool {
        const hook = self.actions orelse return false;
        return hook.shows(hook.ctx, entity, component);
    }

    pub const SpawnPrefab = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, path: []const u8) ?Entity,
    };

    /// The world variables and names are resolved against: the game's when
    /// these are a screen's reactions, this world otherwise.
    pub fn gameWorld(self: *const Context) *World {
        return self.game orelse self.world;
    }

    /// The screen changes rows asked for this frame.
    pub fn requestedScreens(self: *const Context) []const ScreenRequest {
        return self.screen_requests[0..@min(self.screen_request_count, max_screen_requests)];
    }

    /// Ask for a screen change; the host performs it once the frame is over.
    pub fn requestScreen(self: *Context, kind: ScreenRequest.Verb, name: []const u8) void {
        if (name.len == 0 or name.len > max_screen_len) return;
        if (self.screen_request_count >= max_screen_requests) return;
        var request = ScreenRequest{ .kind = kind };
        @memcpy(request.name[0..name.len], name);
        request.name_len = @intCast(name.len);
        self.screen_requests[self.screen_request_count] = request;
        self.screen_request_count += 1;
    }

    /// Forget them (the host calls this once it has performed them).
    pub fn clearScreens(self: *Context) void {
        self.screen_request_count = 0;
    }

    /// The path of the last scene change asked for this frame, or null.
    pub fn requestedScene(self: *const Context) ?[]const u8 {
        if (self.scene_request_count == 0) return null;
        return self.scene_requests[self.scene_request_count - 1].getPath();
    }

    /// Every scene change asked for this frame, in order.
    pub fn requestedScenes(self: *const Context) []const SceneRequest {
        return self.scene_requests[0..@min(self.scene_request_count, max_scene_requests)];
    }

    /// Ask to replace everything with a scene: the host performs it once the
    /// frame is over. A path that is empty or too long is ignored.
    pub fn requestScene(self: *Context, path: []const u8) void {
        const request = SceneRequest.init(path, .replace) orelse return;
        self.requestSceneWith(request);
    }

    /// Ask for a scene change of any mode. Past `max_scene_requests` in one
    /// frame the rest are dropped with a warning.
    pub fn requestSceneWith(self: *Context, request: SceneRequest) void {
        if (request.path_len == 0) return;
        if (self.scene_request_count >= max_scene_requests) {
            log.warn("more than {d} scene changes in one frame; \"{s}\" dropped", .{ max_scene_requests, request.getPath() });
            return;
        }
        self.scene_requests[self.scene_request_count] = request;
        self.scene_request_count += 1;
    }

    /// The line a `@key` names, or null when there is no table or no such key.
    pub fn string(self: *const Context, key: []const u8) ?[]const u8 {
        const hook = self.strings orelse return null;
        return hook.lookup(hook.ctx, key);
    }

    /// Whether an input action is down this frame. False without an input hook,
    /// which is what a headless session with no host has.
    pub fn actionDown(self: *const Context, action: []const u8) bool {
        const hook = self.input orelse return false;
        if (action.len == 0) return false;
        return hook.down(hook.ctx, action);
    }

    /// How far an input action is pushed this frame: 0 or 1 for a digital
    /// action, `-1 … 1` for an axis one. 0 without an input hook.
    pub fn actionValue(self: *const Context, action: []const u8) f32 {
        const hook = self.input orelse return 0;
        if (action.len == 0) return 0;
        return hook.value(hook.ctx, action);
    }

    /// Whether an input action is down for `entity`'s `PlayerSlot` (slot 1 when absent).
    pub fn actionDownFor(self: *const Context, entity: Entity, action: []const u8) bool {
        return self.actionDownOf(slotOf(self.world, entity), action);
    }

    /// Whether an input action is down for player `slot`.
    pub fn actionDownOf(self: *const Context, slot: u8, action: []const u8) bool {
        const hook = self.input orelse return false;
        if (action.len == 0) return false;
        if (hook.down_slot) |reader| return reader(hook.ctx, slot, action);
        return hook.down(hook.ctx, action);
    }

    /// How far an input action is pushed for `entity`'s `PlayerSlot` (slot 1 when absent).
    pub fn actionValueFor(self: *const Context, entity: Entity, action: []const u8) f32 {
        const hook = self.input orelse return 0;
        if (action.len == 0) return 0;
        const slot = slotOf(self.world, entity);
        if (hook.value_slot) |reader| return reader(hook.ctx, slot, action);
        return hook.value(hook.ctx, action);
    }

    /// Whether the project's input map has `action`: what tells "not held"
    /// from "nothing this game has", for a behaviour that stays out of the way
    /// until the project asks for it (the `PlayerController`'s crouch).
    pub fn actionBound(self: *const Context, action: []const u8) bool {
        const hook = self.input orelse return false;
        const reader = hook.bound orelse return false;
        return action.len > 0 and reader(hook.ctx, action);
    }

    /// The `NetRequest` raised this frame, or null.
    pub fn requestedNet(self: *const Context) ?NetRequest {
        if (self.net_request.verb == .none) return null;
        return self.net_request;
    }

    fn slotOf(world: *const World, entity: Entity) u8 {
        const player_slot = world.getComponent(entity, @import("player_slot.zig").PlayerSlot) orelse return 1;
        return if (player_slot.slot >= 1) player_slot.slot else 1;
    }

    /// Forget the requests (the host calls this once it has performed them).
    pub fn clearScene(self: *Context) void {
        self.scene_request_count = 0;
    }

    /// Walk `entity` at `velocity` m/s. False without a physics hook.
    pub fn moveCharacter(self: *const Context, entity: Entity, velocity: [4]f32) bool {
        const hook = self.physics orelse return false;
        return hook.move(hook.ctx, entity, velocity);
    }

    /// Set `entity`'s upward speed. False without a physics hook.
    pub fn jumpCharacter(self: *const Context, entity: Entity, speed: f32) bool {
        const hook = self.physics orelse return false;
        return hook.jump(hook.ctx, entity, speed);
    }

    /// Ask for a save (or a load). Performed once the frame is over; the last
    /// asker wins, and a slot that is empty or too long is ignored.
    pub fn requestSave(self: *Context, slot: []const u8, load: bool) void {
        const name = if (slot.len == 0) "quick" else slot;
        if (name.len > max_slot_len) return;
        @memcpy(self.save_slot[0..name.len], name);
        self.save_slot_len = @intCast(name.len);
        self.save_is_load = load;
    }

    /// The save a row asked for, or null.
    pub fn requestedSave(self: *const Context) ?SaveRequest {
        if (self.save_slot_len == 0) return null;
        return .{ .slot = self.save_slot[0..self.save_slot_len], .load = self.save_is_load };
    }

    /// Forget the request (the host calls this once it has performed it).
    pub fn clearSave(self: *Context) void {
        self.save_slot_len = 0;
    }

    /// Ask for a level change; past `max_level_requests` in one frame the
    /// rest are dropped with a warning.
    pub fn requestLevel(self: *Context, request: LevelRequest) void {
        if (self.level_request_count >= max_level_requests) {
            log.warn("more than {d} level changes in one frame; one dropped", .{max_level_requests});
            return;
        }
        self.level_requests[self.level_request_count] = request;
        self.level_request_count += 1;
    }

    /// The level changes rows asked for this frame, in order.
    pub fn requestedLevels(self: *const Context) []const LevelRequest {
        return self.level_requests[0..@min(self.level_request_count, max_level_requests)];
    }
};

/// Drain this frame's events: tell the watcher about each, then run every
/// matching reaction row on the entity the event is about.
pub fn run(ctx: *Context) void {
    var index: usize = 0;
    // Not a `for` loop: an action may emit into the NEXT frame's queue, and a
    // reaction may destroy entities, but the queue itself only grows through
    // `emitNextFrame`, so walking by index is stable.
    while (index < ctx.bus.queue.items.len) : (index += 1) answer(ctx, ctx.bus.queue.items[index]);
}

/// Tell the watcher of one event and run its rows. What the rows make of a
/// guess is a guess too.
fn answer(ctx: *Context, event: Event) void {
    const before = ctx.bus.predicting;
    ctx.bus.predicting = before or event.predicted;
    defer ctx.bus.predicting = before;
    if (ctx.watch) |watch| watch.call(watch.ctx, &event);
    if (!event.answered) runFor(ctx, &event);
}

/// **Drain only what was emitted since the queue was `from` long**, and take
/// it off again: what an action's handler said, answered while the handler
/// still runs (`ops/action_handlers.zig`).
pub fn runSince(ctx: *Context, from: usize) void {
    var index = from;
    while (index < ctx.bus.queue.items.len) : (index += 1) answer(ctx, ctx.bus.queue.items[index]);
    ctx.bus.queue.items.len = @min(from, ctx.bus.queue.items.len);
}

/// The most events whose rows run with the action that said them.
pub const max_said: usize = 32;

/// **The rows of what an action's handler said for the next frame**, from
/// `from` on in that queue, and of what those say in turn. They run in the
/// action, on every machine that runs it: what they do is a part of it, and
/// is taken back with it (`ops/action_undo.zig`). The next frame only tells of
/// these events: the trace, and the scripts that listen.
pub fn answerSaid(ctx: *Context, from: usize) void {
    const before = ctx.bus.predicting;
    defer ctx.bus.predicting = before;
    const queued = ctx.bus.queue.items.len;
    var index = from;
    while (index < ctx.bus.next.items.len) : (index += 1) {
        const past = index - from >= max_said;
        // Rows that answer each other for ever go on a frame at a time where
        // this machine decides, and stop where it only shows.
        if (past and !ctx.onlyShows()) return;
        const said = &ctx.bus.next.items[index];
        said.answered = true;
        if (past) continue;
        const event = said.*;
        ctx.bus.predicting = before or event.predicted;
        runFor(ctx, &event);
        // A row's own change of a variable is heard in the drain it runs in.
        // This is none: in the next one, with the rest.
        for (ctx.bus.queue.items[queued..]) |change| ctx.bus.emitNextFrame(change);
        ctx.bus.queue.items.len = queued;
    }
}

/// Whether a row only plays something: it changes nothing a player could be
/// told differently about.
pub fn isForShow(do: Action) bool {
    return switch (do) {
        .play_sound, .rumble, .cue => true,
        else => false,
    };
}

/// **Only what an event looks and sounds like**: the rows of `isForShow`, for
/// a thing whose rules another machine runs.
pub fn showFor(ctx: *Context, event: *const Event) void {
    runRows(ctx, event, true);
}

/// Run the rows of one event (public so a test can drive one event alone).
pub fn runFor(ctx: *Context, event: *const Event) void {
    runRows(ctx, event, false);
}

fn runRows(ctx: *Context, event: *const Event, for_show: bool) void {
    if (event.source == sparse_set.null_entity) return;
    if (!ctx.world.isAlive(event.source)) return;
    var around = if (event.kind.isHeardAround()) ctx.world.getParent(event.source) else null;
    runRowsOf(ctx, event, event.source, for_show);
    while (around) |entity| {
        around = if (ctx.world.isAlive(entity)) ctx.world.getParent(entity) else null;
        runRowsOf(ctx, event, entity, for_show);
    }
}

/// The rows on `entity` that `event` runs.
fn runRowsOf(ctx: *Context, event: *const Event, entity: Entity, for_show: bool) void {
    // An empty target means the entity the row is on.
    var here = event.*;
    here.source = entity;
    var room: [max_question_len]u8 = undefined;
    for (ctx.registry.allMetas()) |*meta| {
        const table = meta.rowTable(table_name) orelse continue;
        // A `reactions` table is always a `[N]Row`; a component that spelled the
        // name with a different row type would be a silent mis-read, so skip it
        // loudly instead.
        if (table.stride != @sizeOf(Row)) {
            log.warn("{s}.reactions is not a reaction row table; ignored", .{meta.name});
            continue;
        }
        var row_index: usize = 0;
        while (true) : (row_index += 1) {
            // Everything is re-read per row: an action may destroy the very
            // entity the component lives on, and the loop must not touch freed
            // bytes afterwards (the same rule `self:set` follows for tables).
            if (!ctx.world.isAlive(entity)) return;
            const ptr = ctx.world.getComponentByMeta(entity, meta) orelse break;
            if (row_index >= field_access.rowCount(ptr, table)) break;
            var row: Row = .{};
            @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, row_index)[0..@sizeOf(Row)]);
            if (for_show and !isForShow(row.do)) continue;
            if (!row.matches(event)) continue;
            const said = if (ctx.fill) |filler| filler.fill(event, &row, &room) else row.getValue();
            perform(ctx, &here, &row, said);
        }
    }
}

/// `said` is the row's `value` as the player reads it, for a row that says something.
fn perform(ctx: *Context, event: *const Event, row: *const Row, said: []const u8) void {
    switch (row.do) {
        .destroy => {
            const target = resolveTarget(ctx, row.getTarget(), event.source) orelse return;
            if (isKeptOut(ctx, target.world, row)) return;
            _ = target.world.destroyEntity(target.entity);
        },
        .set_field => setField(ctx, event, row, said),
        .add_to_variable => {
            if (isKeptOut(ctx, ctx.gameWorld(), row)) return;
            const delta = parseNumber(row.getValue()) orelse 1;
            noteVariable(ctx, row.getTarget(), variables.addNumber(ctx.gameWorld(), row.getTarget(), delta));
        },
        .set_variable => {
            if (isKeptOut(ctx, ctx.gameWorld(), row)) return;
            const name = row.getTarget();
            const text = row.getValue();
            if (parseNumber(text)) |number| {
                noteVariable(ctx, name, variables.setNumber(ctx.gameWorld(), name, number));
            } else if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "false")) {
                noteVariable(ctx, name, variables.setFlag(ctx.gameWorld(), name, text[0] == 't'));
            } else {
                noteVariable(ctx, name, variables.setText(ctx.gameWorld(), name, text));
            }
        },
        .play_sound => {
            const sound = ctx.sound orelse return;
            const volume = parseNumber(row.getValue()) orelse 1;
            sound.call(sound.ctx, row.getTarget(), @floatCast(volume));
        },
        .show_text => {
            const target = resolveTarget(ctx, row.getTarget(), event.source) orelse return;
            if (isKeptOut(ctx, target.world, row)) return;
            if (target.world.getComponentMut(target.entity, label_mod.Label)) |label| {
                label.setText(said);
                label.clearResolved();
            } else if (target.world.getComponentMut(target.entity, text_mod.Text)) |text| {
                text.setText(said);
            }
        },
        .load_scene => {
            const mode = parseSceneMode(row.getValue()) orelse {
                log.warn("load_scene {s}: \"{s}\" is not replace, additive, unload or swap; nothing loaded", .{ row.getTarget(), row.getValue() });
                return;
            };
            var request = SceneRequest.init(row.getTarget(), mode) orelse return;
            // A screen's widget is in no game scene, so it has none to swap out.
            if (ctx.game == null) request.source = event.source;
            ctx.requestSceneWith(request);
        },
        .emit_event => {
            var out = Event{ .kind = .custom, .source = event.source, .other = event.other, .row = event.row };
            out.setName(row.getTarget());
            out.number = parseNumber(row.getValue()) orelse 0;
            ctx.bus.emitNextFrame(out);
        },
        .enable, .disable => setEnabled(ctx, event, row, row.do == .enable),
        .save_game => ctx.requestSave(row.getTarget(), false),
        .load_game => ctx.requestSave(row.getTarget(), true),
        .show_screen => ctx.requestScreen(.show, screenTargetOf(ctx, event, row)),
        .hide_screen => ctx.requestScreen(.hide, screenTargetOf(ctx, event, row)),
        .toggle_screen => ctx.requestScreen(.toggle, screenTargetOf(ctx, event, row)),
        .quit_game => ctx.quit_requested = true,
        .rumble => if (ctx.rumble) |hook| hook.call(hook.ctx, ctx.world, event.source, row.getValue()),
        .pad_light => if (ctx.pad_light) |hook| hook.call(hook.ctx, ctx.world, event.source, row.getValue()),
        .cue => if (ctx.cue) |hook| {
            const about = if (std.mem.eql(u8, row.getValue(), "other") and event.other != sparse_set.null_entity) event.other else event.source;
            // A screen's widget stands nowhere in the game.
            hook.call(hook.ctx, row.getTarget(), if (ctx.game == null) about else null);
        },
        .start_level => ctx.requestLevel(LevelRequest.init(.start, row.getTarget())),
        .complete_level => ctx.requestLevel(LevelRequest.init(.complete, "")),
        .leave_level => ctx.requestLevel(LevelRequest.init(.leave, "")),
        .host_game => ctx.net_request = NetRequest.init(.host, row.getTarget(), row.getValue()),
        .join_game => ctx.net_request = NetRequest.init(.join, row.getTarget(), row.getValue()),
        .leave_game => ctx.net_request = NetRequest.init(.leave, "", ""),
        .enter_context, .leave_context => switchContext(ctx, event, row, row.do == .enter_context),
        .type_text, .type_key => if (ctx.typist) |hook| hook.call(hook.ctx, ctx.world, row.getTarget(), row.getValue(), row.do == .type_key),
        .ask => if (ctx.asker) |hook| hook.call(hook.ctx, ctx.world, event.source, event.row, row.getTarget(), said),
        .play_effect => if (ctx.effect) |hook| hook.call(hook.ctx, ctx.world, event.source, row.getTarget(), row.getValue()),
        .play_timeline, .stop_timeline, .skip_timeline => timeline(ctx, event, row),
        .start_talk, .stop_talk => talk(ctx, event, row),
        .start_quest => {
            if (isKeptOut(ctx, ctx.gameWorld(), row)) return;
            quest_control.start(ctx.gameWorld(), quest_control.nameOf(row.getTarget()), false) catch |err| {
                log.warn("the quest \"{s}\" was not started ({s})", .{ row.getTarget(), @errorName(err) });
            };
        },
    }
}

/// The conversation a row means: the one its target names, or its own entity's.
fn talk(ctx: *Context, event: *const Event, row: *const Row) void {
    const world = ctx.gameWorld();
    if (isKeptOut(ctx, world, row)) return;
    const name = row.getTarget();
    const own: ?Entity = if (name.len == 0 and ctx.game == null) event.source else null;
    const entity = own orelse talk_control.find(world, name) orelse blk: {
        if (row.do != .start_talk or name.len == 0) return;
        break :blk talk_control.findOrMake(world, name) catch return;
    };
    if (row.do == .start_talk) talk_control.start(world, entity, null) else talk_control.stop(world, entity);
}

/// The time line a row means: the one its target names, or its own entity's.
fn timeline(ctx: *Context, event: *const Event, row: *const Row) void {
    const world = ctx.gameWorld();
    if (isKeptOut(ctx, world, row)) return;
    const name = row.getTarget();
    const own: ?Entity = if (name.len == 0 and ctx.game == null) event.source else null;
    const entity = own orelse timeline_control.find(world, name) orelse blk: {
        if (row.do != .play_timeline or name.len == 0) return;
        break :blk timeline_control.findOrMake(world, name) catch return;
    };
    switch (row.do) {
        .play_timeline => timeline_control.play(world, entity, .{}),
        .stop_timeline => timeline_control.stop(world, entity),
        .skip_timeline => timeline_control.skip(world, entity),
        else => unreachable,
    }
}

/// An `enter_context` or `leave_context` row: the player the row names, else
/// the one who came (the car's trigger knows who got in), else whose entity
/// the row is on.
fn switchContext(ctx: *Context, event: *const Event, row: *const Row, on: bool) void {
    const world = ctx.gameWorld();
    if (isKeptOut(ctx, world, row)) return;
    // A screen's widget is in its own world: its ids mean nothing in the game's.
    const in_game = ctx.game == null;
    const player: u8 = if (parseNumber(row.getValue())) |number| wanted: {
        if (!(number >= 1 and number <= input_context.max_players)) {
            log.warn("{s} {s}: \"{s}\" is not a player, 1 to {d}", .{ @tagName(row.do), row.getTarget(), row.getValue(), input_context.max_players });
            return;
        }
        break :wanted @intFromFloat(number);
    } else if (!in_game) 1 else (if (event.other != sparse_set.null_entity) input_context.slotOf(world, event.other) else null) orelse
        input_context.slotOf(world, event.source) orelse 1;
    const done = input_context.set(world, player, row.getTarget(), on, if (in_game) event.source else null) catch false;
    if (!done) log.warn("{s} {s}: no room for it on player {d}'s InputContext, or no entity to put one on", .{ @tagName(row.do), row.getTarget(), player });
}

/// Whether a screen's row may not write into `world`, a match's (`Context.match_told`): the
/// other machines would never hear of it. Said once.
fn isKeptOut(ctx: *Context, world: *const World, row: *const Row) bool {
    const told = ctx.match_told orelse return false;
    if (world == ctx.world) return false;
    if (!told.*) log.warn("reaction: {t} \"{s}\" on the screen {s} changes nothing: this match is the same on every machine, and a screen is this player's alone (docs/UI.md -> \"Values\")", .{ row.do, row.getTarget(), ctx.own_screen });
    told.* = true;
    return true;
}

/// The screen a row means: its `target`, or - for a row ON a screen with no
/// target - the screen the row itself belongs to, which is what makes a Resume
/// button one row with nothing to type.
fn screenTargetOf(ctx: *Context, event: *const Event, row: *const Row) []const u8 {
    const target = row.getTarget();
    if (target.len != 0) return target;
    if (ctx.own_screen.len != 0) return ctx.own_screen;
    return owningScreenName(ctx.world, event.source);
}

/// The name of the screen an entity belongs to (itself or an ancestor), or "".
pub fn owningScreenName(world: *World, entity: Entity) []const u8 {
    var current = entity;
    var hops: usize = 0;
    while (hops < 16) : (hops += 1) {
        if (world.getComponent(current, screen_mod.Screen)) |screen| return screen.getName();
        current = world.getParent(current) orelse return "";
    }
    return "";
}

/// Tell the bus a variable changed, so `variable` rows and `zigame.on` see it.
/// A screen's reaction announces it on the GAME's bus (next frame), because
/// that is where the rows that care about the score live.
fn noteVariable(ctx: *Context, name: []const u8, change: ?variables.Change) void {
    const applied = change orelse {
        log.warn("reaction: no variable called \"{s}\" (add it to the scene's Variables)", .{name});
        return;
    };
    if (ctx.game_bus) |bus| {
        var out = Event{ .kind = .variable, .source = applied.entity, .number = applied.number };
        out.setName(name);
        bus.emitNextFrame(out);
        return;
    }
    ctx.bus.emitNamed(.variable, name, applied.entity, applied.number);
}

/// `Component.field` on this entity, or `Name/Component.field` on another.
const FieldTarget = struct {
    world: *World,
    entity: Entity,
    meta: *const ComponentMeta,
    field: *const FieldDescriptor,
};

fn parseFieldTarget(ctx: *Context, text: []const u8, source: Entity) ?FieldTarget {
    var rest = text;
    var found = Target{ .world = ctx.world, .entity = source };
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        found = resolveTarget(ctx, rest[0..slash], source) orelse return null;
        rest = rest[slash + 1 ..];
    }
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return null;
    const meta = ctx.registry.getMetaByName(rest[0..dot]) orelse return null;
    const field = meta.field(rest[dot + 1 ..]) orelse return null;
    return .{ .world = found.world, .entity = found.entity, .meta = meta, .field = field };
}

fn setField(ctx: *Context, event: *const Event, row: *const Row, said: []const u8) void {
    const target = parseFieldTarget(ctx, row.getTarget(), event.source) orelse {
        log.warn("reaction: \"{s}\" is not a Component.field on this scene", .{row.getTarget()});
        return;
    };
    if (isKeptOut(ctx, target.world, row)) return;
    const ptr = target.world.getComponentByMetaMut(target.entity, target.meta) orelse return;
    writeText(ptr, target.field, said) catch {
        // As the row has it: what a player typed is never in a log.
        log.warn("reaction: cannot write \"{s}\" to {s}.{s}", .{ row.getValue(), target.meta.name, target.field.name });
    };
    if (target.meta.type_id == label_mod.meta.type_id) {
        const label = target.world.getComponentMut(target.entity, label_mod.Label) orelse return;
        label.clearResolved();
    }
}

fn setEnabled(ctx: *Context, event: *const Event, row: *const Row, value: bool) void {
    var rest = row.getTarget();
    var found = Target{ .world = ctx.world, .entity = event.source };
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        found = resolveTarget(ctx, rest[0..slash], event.source) orelse return;
        rest = rest[slash + 1 ..];
    }
    const meta = ctx.registry.getMetaByName(rest) orelse {
        log.warn("reaction: there is no component called \"{s}\"", .{rest});
        return;
    };
    if (isKeptOut(ctx, found.world, row)) return;
    const ptr = found.world.getComponentByMetaMut(found.entity, meta) orelse return;
    // A component says "off" with whichever switch it has: `enabled` first
    // (Spinner, Script, Timer), then `visible` (Label, MeshRenderer), then
    // `playing` (ParticleEmitter, Animator).
    for ([_][]const u8{ "enabled", "visible", "playing" }) |name| {
        const field = meta.field(name) orelse continue;
        if (field.field_type != .bool) continue;
        field_access.writeBool(ptr, field, value);
        return;
    }
    log.warn("reaction: {s} has no enabled/visible/playing to switch", .{meta.name});
}

/// Write a text value into a field of any type, the way a reaction row means
/// it: `"3"` into a number, `"true"` into a bool, `"1, 2, 3"` into a vector,
/// a variant name into an enum, an id into an entity reference.
pub fn writeText(ptr: [*]u8, field: *const FieldDescriptor, text: []const u8) !void {
    switch (field.field_type) {
        .float => field_access.writeFloat(ptr, field, parseNumber(text) orelse return error.NotANumber),
        .int => {
            const number = parseNumber(text) orelse return error.NotANumber;
            try field_access.writeInt(ptr, field, wholeOf(@round(number)) orelse return error.NotANumber);
        },
        .bool => field_access.writeBool(ptr, field, parseBool(text) orelse return error.NotABool),
        .vec2, .vec3, .vec4, .color => {
            var lanes = [4]f32{ 0, 0, 0, 1 };
            var iter = std.mem.tokenizeAny(u8, text, ", ");
            var lane: usize = 0;
            while (iter.next()) |part| : (lane += 1) {
                if (lane >= 4) break;
                lanes[lane] = @floatCast(parseNumber(part) orelse return error.NotANumber);
            }
            if (lane == 0) return error.NotANumber;
            field_access.writeLanes(ptr, field, lanes);
        },
        .string => try field_access.writeString(ptr, field, text),
        .enum_field => try field_access.writeEnumName(ptr, field, text),
        .entity => {
            const number = parseNumber(text) orelse return error.NotANumber;
            const entity = std.math.cast(Entity, wholeOf(@max(0, number)) orelse return error.NotANumber);
            field_access.writeEntity(ptr, field, entity orelse return error.NotANumber);
        },
    }
}

/// The whole part of `number`, or null where no field could hold it: what a row writes may
/// come from a player who typed `1e30`, and `@intFromFloat` of that is a panic or worse.
fn wholeOf(number: f64) ?i64 {
    // 2^63 is exact in an f64, and one more than an i64 holds. NaN is not below it either.
    if (!(@abs(number) < 0x1p63)) return null;
    return @intFromFloat(number);
}

/// A number as a reaction row spells one (`5`, `-1`, `0.25`).
pub fn parseNumber(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    return std.fmt.parseFloat(f64, trimmed) catch null;
}

fn parseBool(text: []const u8) ?bool {
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

/// An entity a row names, and the world it lives in.
const Target = struct { world: *World, entity: Entity };

/// **The entity a row's `target` names.** Empty is the event's own entity. A
/// name is looked up in this world first and then — for a SCREEN's rows,
/// whose `ctx.game` is set — in the game's: a Button's `destroy Crate` means
/// the game's Crate unless the screen has a widget called that
/// (docs/UI.md -> "The events, and the reaction rows").
fn resolveTarget(ctx: *const Context, name: []const u8, source: Entity) ?Target {
    if (name.len == 0) return .{ .world = ctx.world, .entity = source };
    if (findByName(ctx.world, name)) |entity| return .{ .world = ctx.world, .entity = entity };
    const game = ctx.game orelse return null;
    const entity = findByName(game, name) orelse return null;
    return .{ .world = game, .entity = entity };
}

/// The lowest-id entity with this name, so a scene with two behaves the same
/// way twice.
pub fn findByName(world: *World, name: []const u8) ?Entity {
    var found: ?Entity = null;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const candidate = world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, candidate, name)) continue;
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("reactions_tests.zig");
}
