//! **A game's screens** (docs/UI.md): the stack of shown screens, the start
//! and pause screens, the screens' input and bindings, their layout for a
//! window size, and the `show_screen` / `hide_screen` / `get_screens` /
//! `screen_layout` ops. `Session` keeps the public ones as methods and wires
//! the ops into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const scene_ops = @import("scene_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const net_ops = @import("net_ops.zig");
const audio_ops = @import("audio_ops.zig");
const input_ops = @import("input_ops.zig");
const pad_ops = @import("pad_ops.zig");
const player_ops = @import("player_ops.zig");
const cue_ops = @import("cue_ops.zig");
const controller_ops = @import("controller_ops.zig");
const join_ops = @import("join_ops.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const save_ops = @import("save_ops.zig");
const read_aloud_ops = @import("read_aloud_ops.zig");
const settings_page_ops = @import("settings_page_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const tick_ops = @import("tick_ops.zig");
const script_ops = @import("script_ops.zig");
const quest_ops = @import("quest_ops.zig");
const film_ops = @import("film_ops.zig");
const story_ops = @import("story_ops.zig");
const story_screen = @import("story_screen.zig");
const talk_ops = @import("talk_ops.zig");
const ui_ops = @import("ui_ops.zig");
const hands_ops = @import("hands_ops.zig");
const typing_ops = @import("typing_ops.zig");
const question_ops = @import("question_ops.zig");
const carry_ops = @import("carry_ops.zig");
const keyboard_ops = @import("keyboard_ops.zig");
const value_ops = @import("value_ops.zig");
const window_ops = @import("window_ops.zig");
const motion_ops = @import("motion_ops.zig");
const language_ops = @import("language_ops.zig");
const reactions_mod = @import("../components/reactions.zig");
const input_map = @import("../runtime/input_map.zig");
const harness_replay = @import("../harness/replay.zig");
const screen_files = @import("../project/screen_files.zig");
const behaviour = @import("../project/behaviour.zig");
const ui = @import("../ui/mod.zig");
const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

// A recording's header names every screen that was up as it began.
comptime {
    std.debug.assert(harness_replay.max_initial_screens >= ui.stack.max_shown);
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// **Substitute every `{name}` the world shows**, without advancing
/// anything else: the bound `Label`s of the HUD and the bound fields of any
/// screen that is up.
///
/// A stopped session runs this every frame, so the editor's preview reads
/// "Pickups: 0 / 3" rather than "Pickups: {coins} / {total}" before anyone
/// presses Play. **`screenshot` runs it too**, and that is the point of
/// having a named door: `zigame screenshot` opens a session, loads a scene
/// and renders with no tick anywhere in between, so every headless shot of
/// a template with a HUD used to picture the braces while the editor beside
/// it pictured the numbers (2026-09-06). Bindings only — nothing takes
/// input and no behaviour runs.
pub fn resolveBindings(self: *Session) void {
    var ctx = script_ops.behaviourContext(self);
    components.behaviours.resolveLabels(&ctx);
    resolveScreenBindings(self);
}

// ─── `zigame.ui.*` (docs/UI.md) ─────────────────────────────────────

/// `zigame.ui` showing a screen (or toggling it). False when it could not.
pub fn scriptScreenShow(ctx: *anyopaque, name: []const u8, toggle: bool) bool {
    const self = from(ctx);
    showScreenNamed(self, name, toggle) catch return false;
    return true;
}

/// `zigame.ui` taking a screen down. False when there was nothing to take down.
pub fn scriptScreenHide(ctx: *anyopaque, name: []const u8) bool {
    const self = from(ctx);
    return hideScreenNamed(self, name);
}

/// `zigame.ui` asking whether a screen is shown.
pub fn scriptScreenIsShown(ctx: *anyopaque, name: []const u8) bool {
    const self = from(ctx);
    return self.screens.isShown(name);
}

/// `zigame.ui`'s focused widget on a screen, its name copied into `buffer`.
pub fn scriptScreenFocus(ctx: *anyopaque, name: []const u8, buffer: []u8) []const u8 {
    const self = from(ctx);
    const instance = self.screens.find(name) orelse return buffer[0..0];
    const focused = instance.world.getName(instance.focus) orelse return buffer[0..0];
    const length = @min(focused.len, buffer.len);
    @memcpy(buffer[0..length], focused[0..length]);
    return buffer[0..length];
}

// ─── Screens, the theme and the strings table (docs/UI.md) ──────────
//
// A screen is `ui/<name>.json`, an ordinary scene file loaded into a world
// of ITS OWN (`src/ui/stack.zig` says why). The Session owns the stack, so
// this is where the file I/O, the tick and the ops meet; everything below
// it is pure.

/// The names of screens that are up, kept while they are taken down.
pub const Names = struct {
    buffers: [ui.stack.max_shown][ui.stack.max_name_len]u8 = undefined,
    lengths: [ui.stack.max_shown]usize = @splat(0),
    count: usize = 0,

    fn add(self: *Names, name: []const u8) void {
        if (self.count == self.buffers.len) return;
        const length = @min(name.len, ui.stack.max_name_len);
        @memcpy(self.buffers[self.count][0..length], name[0..length]);
        self.lengths[self.count] = length;
        self.count += 1;
    }

    fn at(self: *const Names, index: usize) []const u8 {
        return self.buffers[index][0..self.lengths[index]];
    }
};

/// Take every screen down: they belong to the world that listed them, so
/// a scene load ends them. Called from `adoptWorld`.
pub fn resetScreens(self: *Session) void {
    rememberOverlays(self);
    takeDown(self);
}

/// **Play begins**: the screens somebody has up to work on, for `endPlay`.
pub fn beginPlay(self: *Session) void {
    self.screens_at_play = .{};
    for (self.screens.shown()) |instance| {
        // These two are up for as long as the engine asks a player something, and a story's
        // for as long as it has something to say.
        if (instance.by_itself or join_ops.isEngineScreen(self, instance.name()) or lost_pad_ops.isEngineScreen(self, instance.name())) continue;
        self.screens_at_play.add(instance.name());
    }
}

/// **Stop**: the screens, and what a script asked of the mouse, as they were at
/// Play. A pause screen the game left up would cover the scene being worked on,
/// and hold the next Play from its first frame.
pub fn endPlay(self: *Session) void {
    takeDown(self);
    showAgain(self, &self.screens_at_play);
}

fn showAgain(self: *Session, names: *const Names) void {
    for (0..names.count) |index| {
        const name = names.at(index);
        if (self.screens.isShown(name)) continue;
        showScreenNamed(self, name, false) catch |err| {
            log.warn("screen \"{s}\" not shown again ({s})", .{ name, @errorName(err) });
        };
    }
}

fn takeDown(self: *Session) void {
    self.screens.clear();
    self.screen_state.reset();
    self.quit_requested = false;
    self.cursor_locked = false;
    self.cursor_visible = true;
    self.ui_repeat.reset();
    self.ui_last_pointer = null;
    hands_ops.reset(self);
}

/// **The game host starts the game**: play, and the scene's
/// `show_on_start` screens. `zigame run` (windowed and headless) and a
/// packaged game call this once, at launch.
pub fn startGame(self: *Session) api.Error!void {
    try self.ops().setPlayState(.playing);
    // The player's options (volumes, full screen) before anything plays.
    gameflow_ops.applyPlayerSettings(self);
    showStartScreens(self);
    rememberStartedScene(self);
}

/// **The game host, after a scene load stopped play** (a `load_scene` row,
/// a `SceneLoader`, a hot reload): play again, and decide what comes up
/// (docs/UI.md -> "`show_on_start` is the GAME host's"):
///
///  - a DIFFERENT scene — a new level, with its own start card — shows its
///    `show_on_start` screens, as a game start does;
///  - the scene that was ALREADY open — Retry, restart, a hot reload — keeps
///    playing: its start screens do NOT come back, and the screens that
///    take no input and were up at the load (the HUD) do.
///
/// Either way it plays at full speed: the script that would have ended a slow
/// motion went with the scene before.
///
/// It used to show the start screens after every load. With game over as
/// a project's start card, Retry reloaded, game over came back, and the
/// same click pressed Retry again — for ever; in the templates, Retry
/// landed on the title (the coordinator's closing drive, 2026-09-24).
pub fn resumeGameAfterLoad(self: *Session) void {
    self.ops().setPlayState(.playing) catch |err| log.err("play failed: {s}", .{@errorName(err)});
    self.time_scale = 1;
    const current = self.scene_path orelse "";
    if (!std.mem.eql(u8, current, self.started_scene[0..self.started_scene_len])) {
        showStartScreens(self);
        rememberStartedScene(self);
        return;
    }
    showAgain(self, &self.overlays_at_load);
}

/// Whether the program is the game itself (`startGame`), and not an editor or
/// a tool that plays it.
pub fn isGame(self: *const Session) bool {
    return self.started_scene_len != 0;
}

fn rememberStartedScene(self: *Session) void {
    const current = self.scene_path orelse "";
    const length = @min(current.len, self.started_scene.len);
    @memcpy(self.started_scene[0..length], current[0..length]);
    self.started_scene_len = length;
}

/// The screens that take no input and were up when a load took them down
/// (the HUD): what a reload of the same scene puts back. Recorded by
/// `adoptWorld`, read by `resumeGameAfterLoad`.
fn rememberOverlays(self: *Session) void {
    self.overlays_at_load = .{};
    for (self.screens.shown()) |instance| {
        // A bag or a question left open is not part of a fresh start, and the stories of
        // the new scene bring their own screens up.
        if (instance.captures_input or instance.layer == .window or instance.layer == .dialog or instance.by_itself) continue;
        self.overlays_at_load.add(instance.name());
    }
}

/// **Put up what the scene says a GAME starts with** (`show_on_start`).
///
/// It is the game host's call, not the scene loader's, and the difference
/// is the whole reason it is a separate function: `zigame run` and a
/// packaged game start at the title screen, while the editor's preview, a
/// play test and a gate load a scene to WORK on it and would rather not
/// have a full-screen menu over the level every time. A person who wants
/// the title in the editor shows it (`show_screen`), and the host that IS
/// the game calls this.
pub fn showStartScreens(self: *Session) void {
    const listed = components.screens_mod.find(&self.world) orelse return;
    for (listed.rows()) |row| {
        if (!row.show_on_start) continue;
        if (self.screens.isShown(row.getName())) continue;
        showScreenNamed(self, row.getName(), false) catch |err| {
            log.warn("screen \"{s}\" not shown ({s})", .{ row.getName(), @errorName(err) });
        };
    }
}

/// The file a screen's name means: its row's in the scene's `Screens`, or
/// `ui/<name>.json` when no row names it and the project has that file. Null
/// when it is neither. `buffer` holds a path that is made up.
pub fn screenPath(self: *const Session, name: []const u8, buffer: []u8) ?[]const u8 {
    if (components.screens_mod.find(&self.world)) |listed| {
        if (listed.find(name)) |row| return row.resolvePath(buffer);
    }
    // A name is a file's name here, never a path out of `ui/`.
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\:") != null) return null;
    const path = std.fmt.bufPrint(buffer, "ui/{s}.json", .{name}) catch return null;
    return if (self.project.exists(path)) path else null;
}

/// Show one of the scene's screens. `toggle` takes it down again when it is
/// already up, which is what the pause action does.
pub fn showScreenNamed(self: *Session, name: []const u8, toggle: bool) api.Error!void {
    if (name.len == 0) return fail("show_screen", "no screen named", error.InvalidField);
    if (self.screens.find(name)) |instance| {
        // In a match one that a person has up is on their machine alone. Now the
        // game shows it on every machine in the same tick: it is everybody's.
        const theirs = instance.own and controller_ops.matchPlayer(self) != null;
        if (toggle and !theirs) _ = hideScreenNamed(self, name) else instance.own = false;
        return;
    }
    // `join` the game does not list is the engine's join screen: it
    // stays up while the seats are being picked.
    if (join_ops.isEngineScreen(self, name)) {
        if (!self.controllers.joining and !join_ops.ask(self)) {
            return fail("show_screen", "the join screen needs two or more local players and no network match", error.InvalidField);
        }
        _ = try join_ops.show(self);
        return;
    }
    if (keyboard_ops.isEngineScreen(self, name)) {
        return fail("show_screen", "the keyboard comes up by itself when a pad types into a text field", error.InvalidField);
    }
    if (question_ops.isEngineScreen(self, name)) {
        return fail("show_screen", "a question comes up when a row with \"do\": \"ask\" or zigame.ui.ask asks one", error.InvalidField);
    }
    // `controls` and `accessibility` the game does not list are the engine's.
    if (settings_page_ops.isEngineScreen(self, name)) return settings_page_ops.show(self, name);
    if (lost_pad_ops.isEngineScreen(self, name)) {
        _ = try lost_pad_ops.showEngine(self);
        return;
    }
    if (talk_ops.screen.isMeant(self, name)) {
        return fail("show_screen", "the talk screen comes up by itself while somebody speaks (docs/STORY.md)", error.InvalidField);
    }
    if (quest_ops.screen.isMeant(self, name)) {
        return fail("show_screen", "the quests' tracker comes up by itself while a quest is tracked (docs/STORY.md)", error.InvalidField);
    }
    try showFile(self, name, false);
}

/// Put up a screen of the game's that is not up, out of its file. `by_itself` is a
/// story's doing (`Stack.pushByItself`).
pub fn showFile(self: *Session, name: []const u8, by_itself: bool) api.Error!void {
    var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    const path = screenPath(self, name, &path_buffer) orelse
        return fail("show_screen: no row in the scene's Screens and no file ui/<name>.json for", name, error.NotFound);
    if (self.screens.again(name, path) != null) {
        self.screens.sort();
        return sayShown(self, name);
    }

    const pushed = if (by_itself) self.screens.pushByItself(name, path) else self.screens.push(name, path);
    const instance = pushed catch |err| switch (err) {
        error.TooManyScreens => return fail("show_screen: too many screens are up at once (" ++ std.fmt.comptimePrint("{d}", .{ui.stack.max_shown}) ++ ") to show", name, error.InvalidField),
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer _ = self.screens.remove(name);
    const absolute = self.project.resolve(self.allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return fail("show_screen: path escapes the project", path, error.IoFailed),
    };
    defer self.allocator.free(absolute);
    var diag = serialization.Diag{};
    serialization.loadSceneDiag(self.allocator, &instance.world, &self.registry, absolute, &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: error: {s} (screen not shown)", .{ path, detail });
        _ = self.screens.remove(name);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => fail("show_screen: no such file", path, error.NotFound),
            else => fail("show_screen", path, error.InvalidJson),
        };
    };
    instance.adopt();
    // The name the row used wins over the one inside the file: the list is
    // what every door says.
    instance.setName(name);
    self.screens.comeBack(instance);
    window_ops.restore(self, instance);
    self.screens.sort();
    ui.stack.announce(instance, components.screen_mod.shown_event);
    sayShown(self, name);
}

/// The scripts and the log hear of it, and what it shows is of this tick.
fn sayShown(self: *Session, name: []const u8) void {
    resolveScreenBindings(self);
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_shown\",\"screen\":{f}}}", .{std.json.fmt(name, .{})});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.shown_event, name);
}

/// `showScreenNamed` for the person at this machine: their pause key, a button
/// they pressed, a tool. In a network match the screen is theirs alone.
fn showOwn(self: *Session, name: []const u8, toggle: bool) api.Error!void {
    // One that is up already stays whose it is.
    if (self.screens.isShown(name)) {
        if (toggle) _ = hideOwn(self, name);
        return;
    }
    try showScreenNamed(self, name, false);
    if (self.screens.find(name)) |instance| instance.own = true;
}

/// **Whether a screen stops the world**: everything but the UI waits. In a
/// network match a person's own menu does not: the others play on, and a world
/// that stood still here alone would be out of sync with theirs. A screen the
/// game shows is up on every machine in the same tick, and stops them all
/// (docs/NETWORKING.md -> "A menu in a match").
pub fn stopsWorld(self: *const Session) bool {
    const match = controller_ops.matchPlayer(self) != null;
    for (self.screens.shown()) |instance| {
        if (instance.pauses_world and !(match and instance.own)) return true;
    }
    return false;
}

/// Whether a screen has the game's own actions, every player's. In a match a
/// person's own menu has theirs alone, before they are sent (`ownMenu`).
pub fn hasActions(self: *const Session) bool {
    const match = controller_ops.matchPlayer(self) != null;
    for (self.screens.shown()) |instance| {
        if (instance.captures_input and !(match and instance.own)) return true;
    }
    return false;
}

/// Whether a menu of this person's own has the input, in a network match.
pub fn ownMenu(self: *const Session) bool {
    if (controller_ops.matchPlayer(self) == null) return false;
    for (self.screens.shown()) |instance| {
        if (instance.captures_input and instance.own) return true;
    }
    return false;
}

/// Take a screen down. An empty name takes the front one; false when there
/// was nothing to take down.
pub fn hideScreenNamed(self: *Session, name: []const u8) bool {
    return hide(self, name, .hidden);
}

/// `hideScreenNamed` for the person at this machine. A rollback match that goes
/// back to before it does not bring the screen back.
pub fn hideOwn(self: *Session, name: []const u8) bool {
    return hide(self, name, .closed);
}

fn hide(self: *Session, name: []const u8, why: ui.stack.Away) bool {
    var target = name;
    if (target.len == 0) {
        // What a story has up goes when the story says so.
        const front = self.screens.front() orelse self.screens.topOfGame() orelse return false;
        target = front.name();
    }
    var owned: [ui.stack.max_name_len + 1]u8 = undefined;
    const length = @min(target.len, ui.stack.max_name_len);
    @memcpy(owned[0..length], target[0..length]);
    const screen_name = owned[0..length];
    // In a tick that runs again its rows wait for what comes of it (`caughtUp`).
    if (!self.resimulating) if (self.screens.find(screen_name)) |instance| sayHidden(self, instance);
    if (!self.screens.takeDown(screen_name, why)) return false;
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_hidden\",\"screen\":{f}}}", .{std.json.fmt(screen_name, .{})});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.hidden_event, screen_name);
    return true;
}

/// Run its `screen_hidden` rows, before it goes.
fn sayHidden(self: *Session, instance: *ui.Instance) void {
    ui.stack.announce(instance, components.screen_mod.hidden_event);
    var outcome = ui.stack.Outcome{ .hooks = .{ .match_told = matchGuard(self) } };
    ui.stack.runFrame(instance, &self.registry, &self.world, &self.bus, &outcome);
}

/// **A rollback match has gone back and run again**: a screen's own rows hear
/// that it is up after all, or gone after all, and one that was shown on a
/// wrong guess goes for good.
fn caughtUp(self: *Session) void {
    for (self.screens.shown()) |instance| {
        if (instance.told == .hidden) ui.stack.announce(instance, components.screen_mod.shown_event);
    }
    for (self.screens.leaving.items) |instance| {
        if (instance.told == .shown) sayHidden(self, instance);
    }
    var index = self.screens.aside.items.len;
    while (index > 0) {
        index -= 1;
        const instance = self.screens.aside.items[index];
        if (instance.told == .shown and instance.away != .cleared) sayHidden(self, instance);
        if (instance.away == .not_yet) self.screens.neverShown(instance);
    }
}

/// Where a screen's row says that it was kept out of a match that has to be the
/// same on every machine (docs/UI.md -> "Values"); null where it may change the game.
fn matchGuard(self: *Session) ?*bool {
    if (!self.screen_state.is_shared or !behaviour.of(self.project.manifest()).screens_leave_matches_alone) return null;
    return &self.screen_state.has_told_match;
}

fn findEntityByName(world: *const World, name: []const u8) ?Entity {
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (world.getName(entity)) |ent_name| {
            if (std.mem.eql(u8, ent_name, name)) return entity;
        }
    }
    return null;
}

/// A widget on a shown screen.
pub const ScreenWidget = struct { instance: *ui.Instance, entity: Entity };

/// Find a widget entity by name inside `screen_name` (or across all shown screens
/// front-to-back when `screen_name` is empty).
pub fn findScreenWidget(self: *Session, screen_name: []const u8, widget_name: []const u8) ?ScreenWidget {
    if (screen_name.len > 0) {
        const inst = self.screens.find(screen_name) orelse return null;
        const entity = findEntityByName(&inst.world, widget_name) orelse return null;
        return .{ .instance = inst, .entity = entity };
    }
    const list = self.screens.shown();
    var idx: usize = list.len;
    while (idx > 0) {
        idx -= 1;
        if (findEntityByName(&list[idx].world, widget_name)) |entity| {
            return .{ .instance = list[idx], .entity = entity };
        }
    }
    return null;
}

// A script that says every frame what is there already changes nothing, so nothing is laid
// out again for it (`ui/kept.zig`): each of these looks before it writes.

/// `zigame.ui.set_text([screen,] widget, text)` — mutate a `Text` or `Button` inside a shown screen.
pub fn scriptUiSetText(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, text: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    const world = &hit.instance.world;
    if (world.getComponent(hit.entity, components.Text)) |held| {
        if (!held.display_resolved and std.mem.eql(u8, held.getTemplate(), text)) return true;
        world.getComponentMut(hit.entity, components.Text).?.setText(text);
        return true;
    }
    if (world.getComponent(hit.entity, components.Button)) |held| {
        if (!held.display_resolved and std.mem.eql(u8, held.getLabel(), text)) return true;
        world.getComponentMut(hit.entity, components.Button).?.setLabel(text);
        return true;
    }
    return ui_ops.setFieldText(hit.instance, hit.entity, text);
}

/// `zigame.ui.get_text([screen,] widget)` — read a `Text` or `Button`'s displayed string,
/// or what stands in a `TextField`.
pub fn scriptUiGetText(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, buf: []u8) ?[]const u8 {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return null;
    var text: []const u8 = if (hit.instance.world.getComponent(hit.entity, components.Text)) |widget|
        widget.getText()
    else if (hit.instance.world.getComponent(hit.entity, components.Button)) |btn|
        btn.getText()
    else
        ui_ops.fieldText(hit.instance, hit.entity) orelse return null;
    // Which button is drawn in it is this machine's own, and a script plays on
    // every machine of a match and in a replay: it reads what was written.
    if (ui.button_run.has(text)) {
        if (hit.instance.world.getComponent(hit.entity, components.Text)) |widget| {
            text = widget.getTemplate();
        } else if (hit.instance.world.getComponent(hit.entity, components.Button)) |btn| text = btn.getLabel();
    }
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// `zigame.ui.set_visible([screen,] widget, visible)` — toggle widget visibility.
pub fn scriptUiSetVisible(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, visible: bool) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    inline for (.{ components.Panel, components.Text, components.Button, components.Bar, components.Image, components.List, components.TextField, components.Slider, components.Toggle, components.Tabs, components.Dropdown, components.ModelView }) |Widget| {
        if (hit.instance.world.getComponent(hit.entity, Widget)) |held| {
            if (held.visible != visible) hit.instance.world.getComponentMut(hit.entity, Widget).?.visible = visible;
            return true;
        }
    }
    return false;
}

/// `zigame.ui.set_image([screen,] widget, texture)` — swap an `Image` widget's texture path.
pub fn scriptUiSetImage(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, texture: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    const held = hit.instance.world.getComponent(hit.entity, components.Image) orelse return false;
    if (!std.mem.eql(u8, held.getTexture(), texture)) hit.instance.world.getComponentMut(hit.entity, components.Image).?.setTexture(texture);
    return true;
}

/// `zigame.ui.set_bar([screen,] widget, value [, max])` — update a `Bar` widget's fill. The
/// numbers given are the ones shown from now on, not what its `source` says, nor its
/// `max_source` when a `max` came with them.
pub fn scriptUiSetBar(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, value: f32, max_val: ?f32) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    const held = hit.instance.world.getComponent(hit.entity, components.Bar) orelse return false;
    const is_bound = held.source_len != 0 or (max_val != null and held.max_source_len != 0);
    if (held.resolved and !is_bound and held.value == value and held.max == (max_val orelse held.max)) return true;
    const bar = hit.instance.world.getComponentMut(hit.entity, components.Bar).?;
    bar.value = value;
    if (max_val) |top| {
        bar.max = top;
        bar.setMaxSource("");
        bar.has_top = false;
    }
    // Clear any source binding and mark resolved so `ui.bindings.resolve` preserves scripted values.
    bar.setSource("");
    bar.resolved = true;
    return true;
}

/// `zigame.ui.set_focus([screen,] widget)` — move keyboard/gamepad focus to `widget`.
pub fn scriptUiSetFocus(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    hit.instance.setFocus(hit.entity);
    hit.instance.focus_seeded = true;
    // A script that opens a chat opens it to be typed in.
    ui_ops.typeInto(hit.instance, hit.entity);
    return true;
}

/// `zigame.ui.fade(alpha [, duration [, color]])` — set or fade the full-screen overlay curtain.
pub fn scriptUiFade(ctx: *anyopaque, target_alpha: f32, duration: f32, color: ?[4]f32) void {
    const self = from(ctx);
    self.scene_fade.fadeTo(target_alpha, duration, color);
}

/// Perform what a reaction row in the world asked for, once the frame is over.
pub fn performScreenRequest(self: *Session, request: reactions_mod.ScreenRequest) void {
    perform(self, request, showScreenNamed, .hidden);
}

fn perform(self: *Session, request: reactions_mod.ScreenRequest, show: *const fn (*Session, []const u8, bool) api.Error!void, why: ui.stack.Away) void {
    const name = request.getName();
    switch (request.kind) {
        .show => show(self, name, false) catch |err| {
            log.warn("show_screen \"{s}\": {s}", .{ name, @errorName(err) });
        },
        .hide => _ = hide(self, name, why),
        .toggle => show(self, name, true) catch |err| {
            log.warn("toggle_screen \"{s}\": {s}", .{ name, @errorName(err) });
        },
    }
}

/// What every widget shows this frame: `@key`, `{variable}` and a `Bar`'s
/// source, resolved against the GAME's world.
pub fn resolveScreenBindings(self: *Session) void {
    language_ops.follow(self);
    for (self.screens.shown()) |instance| {
        refreshSaveSlots(self, instance);
        ui.bindings.resolve(&instance.world, ui_ops.sourcesOf(self, &instance.world, &instance.view));
    }
}

/// **Fill a shown screen's slot pickers** from `list_saves` when a save was
/// written or deleted since they were made (docs/UI.md -> "Saved games").
/// Free when nothing changed: one walk over one component store. The focus
/// follows a rebuilt row (the same row, or the one above a deleted one).
fn refreshSaveSlots(self: *Session, instance: *ui.Instance) void {
    // The level select, the settings and the credits are filled in the
    // same three places (docs/UI.md -> "The level select").
    gameflow_ops.refreshWidgets(self, instance);
    if (!ui.save_slots.needsRefresh(&instance.world, self.saves_revision)) return;
    const list = save_ops.opListSaves(self, self.allocator) catch |err| {
        log.warn("saved games not listed ({s}); the picker shows none", .{@errorName(err)});
        return;
    };
    defer Session.freeSaveList(self.allocator, list);
    var slots: [ui.save_slots.max_listed]ui.save_slots.Slot = undefined;
    const count = @min(list.len, slots.len);
    for (list[0..count], slots[0..count]) |summary, *slot| slot.* = .{
        .slot = summary.slot,
        .scene = summary.scene,
        .playtime = summary.playtime,
        .written_at = summary.written_at,
        .damaged = summary.reason.len != 0,
    };
    instance.setFocus(ui.save_slots.refresh(&instance.world, .{
        .slots = slots[0..count],
        .revision = self.saves_revision,
        .strings = &self.strings,
    }, instance.focus) catch |err| {
        log.warn("saved games not shown ({s})", .{@errorName(err)});
        return;
    });
}

/// Lay one screen out for a window size, at the end of `out`. The nodes borrow
/// from the screen, so they are valid until it changes.
pub fn layoutScreen(self: *Session, instance: *ui.Instance, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    try ui_ops.appendNodes(self.allocator, try screenNodes(self, instance, width, height), out);
}

/// One shown screen as it is now (`ui_ops.layoutOf`). A window over the running
/// game shows where its focus is only while the keys work it, a conversation while there
/// is something to answer.
pub fn screenNodes(self: *Session, instance: *ui.Instance, width: u32, height: u32) error{OutOfMemory}![]const ui.layout.Node {
    return nodesFor(self, instance, width, height, .player);
}

fn nodesFor(self: *Session, instance: *ui.Instance, width: u32, height: u32, reader: ui_ops.Reader) error{OutOfMemory}![]const ui.layout.Node {
    if (width == 0 or height == 0) return &.{};
    const has_focus = instance.captures_input or instance.asks or self.screens.keys() == instance;
    const focus = if (has_focus) instance.focus else sparse_set.null_entity;
    var window: Window = .{ .session = self, .instance = instance };
    const nodes = try ui_ops.layoutOf(self, &instance.world, &instance.view, focus, width, height, reader, .{ .ctx = &window, .call = Window.enlarge });
    // Whatever else goes by the size of the player's window goes by this as well.
    if (width == self.ui_width and height == self.ui_height) instance.enlarged = instance.view.larger();
    return nodes;
}

/// **Pixels of the player's window for each one a shown screen was drawn with.**
pub fn scaleOf(self: *const Session, instance: *const ui.Instance) f32 {
    return ui.layout.scaleOf(&self.theme, self.ui_width, self.ui_height) * instance.enlarged;
}

/// The window a screen is laid out for.
const Window = struct {
    session: *Session,
    instance: *ui.Instance,
    /// How wide and how tall it is in the screen's own pixels.
    size: [2]f32 = .{ 0, 0 },

    /// **How much larger than its maker drew it a screen is shown** (`ui.enlarge.Ask`):
    /// what the player asked for, as far as everything on it stays whole. Looked for from
    /// the top when the window or their wish is another; while the screen is up it only
    /// ever gets smaller, so a word that grows by a letter and loses it again does not
    /// move the page back and forth. Who speaks says one thing after another, so there
    /// it is looked for each time, and is less than they asked for where a long question
    /// has no room otherwise (`ui.enlarge.standing`).
    fn enlarge(ctx: *anyopaque, options: *const ui.layout.Options, before: ui.enlarge.Found) error{OutOfMemory}!ui.enlarge.Found {
        const self: *Window = @ptrCast(@alignCast(ctx));
        const scale = ui.layout.scaleOf(options.theme, options.width, options.height);
        self.size = .{ @as(f32, @floatFromInt(options.width)) / scale, @as(f32, @floatFromInt(options.height)) / scale };
        const wanted = player_ops.textSize(self.session);
        if (story_screen.boxOf(self.instance)) |entity| {
            const most = @max(wanted, 1);
            const larger = try ui.enlarge.standing(self.session.allocator, &self.instance.world, options.*, .{ .entity = entity, .before = before.larger }, most, .{ .ctx = self, .call = call });
            return .{ .wanted = most, .larger = larger };
        }
        if (!(wanted > 1)) {
            _ = self.prepare(1);
            return .{};
        }
        const most = if (before.wanted == wanted) before.larger else wanted;
        const found = try ui.enlarge.fitting(self.session.allocator, &self.instance.world, options.*, most, .{ .ctx = self, .call = call });
        return .{ .wanted = wanted, .larger = found };
    }

    /// The engine's own screens go by it.
    fn prepare(self: *Window, larger: f32) bool {
        const wide = self.size[0] / larger;
        const tall = self.size[1] / larger;
        lost_pad_ops.fit(self.instance, wide);
        talk_ops.fit(self.instance, &self.session.theme, wide);
        quest_ops.fit(self.instance, wide);
        return settings_page_ops.fit(self.instance, &self.session.theme, wide, tall, larger);
    }

    fn call(ctx: *anyopaque, larger: f32) bool {
        const self: *Window = @ptrCast(@alignCast(ctx));
        return self.prepare(larger);
    }
};

/// **Every widget this frame shows, in paint order**, for a `width` x
/// `height` target: a UI scene's own layout (its bindings resolved) or,
/// in a game scene, every shown screen bottom to top (a film's bars and colour go
/// between a HUD and the rest, `film_ops.zig`) with the subtitles over the game's
/// own, then a scene transition's fade over all of it. The one presentation route: the GPU overlay (`gpu/screen_overlay.zig`) paints these
/// and the web page paints the same list (`web/ui_frame.zig`), so no host has
/// its own idea of where a button is. The nodes borrow from the worlds until
/// they change.
pub fn presentationNodes(self: *Session, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    if (ui.layout.rootOf(&self.world) != null) {
        // A screen's file open as the scene: as it is written, keys looked up.
        ui.bindings.resolve(&self.world, .{ .registry = &self.registry, .strings = &self.strings });
        try ui_ops.appendNodes(self.allocator, try ui_ops.designNodes(self, width, height), out);
        try subtitle_ops.appendNodes(self, width, height, out);
    } else {
        const film = film_ops.over(self, width, height);
        if (film.is_on) {
            // What the game keeps on the picture is under the bars, and the rest over them.
            for (self.screens.shown()) |instance| {
                if (film_ops.placeOf(self, instance) == .under) try appendMoving(self, instance, width, height, out);
            }
            for (film.nodes()) |node| try out.append(self.allocator, node);
        }
        try appendShown(self, film.is_on, width, height, out);
    }
    // A scene transition covers everything, screens included: last.
    if (scene_ops.fadeNode(self, width, height)) |fade| try out.append(self.allocator, fade);
}

/// The screens bottom to top, and what stands over them. `is_film`: those a film has over
/// its bars alone, the others being painted or hidden.
fn appendShown(self: *Session, is_film: bool, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    // A list that is open and a tooltip are over every screen, not only their own,
    // up to a menu that has come up over them.
    const shown = self.screens.shown();
    const going = self.screens.leaving.items;
    var gone: usize = 0;
    var below_from: usize = 0;
    // Under a screen that stops the game: its words wait there with it.
    var has_said = false;
    for (shown, 0..) |instance, index| {
        while (gone < going.len and ui.stack.Stack.isUnder(going[gone], instance)) : (gone += 1) {
            if (!is_film or film_ops.placeOf(self, going[gone]) == .over) try appendMoving(self, going[gone], width, height, out);
        }
        if (instance.captures_input and instance.keyboard == null) {
            try appendOver(self, shown[below_from..index], width, height, out);
            below_from = index;
        }
        if (instance.pauses_world and !has_said) {
            try subtitle_ops.appendNodes(self, width, height, out);
            has_said = true;
        }
        if (!is_film or film_ops.placeOf(self, instance) == .over) try appendMoving(self, instance, width, height, out);
    }
    for (going[gone..]) |instance| {
        if (!is_film or film_ops.placeOf(self, instance) == .over) try appendMoving(self, instance, width, height, out);
    }
    try appendOver(self, shown[below_from..], width, height, out);
    if (!has_said) try subtitle_ops.appendNodes(self, width, height, out);
}

/// One screen but for what stands over all of them, where its movements have it now.
fn appendMoving(self: *Session, instance: *ui.Instance, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    const nodes = try screenNodes(self, instance, width, height);
    const base = out.items.len;
    const own = nodes[0..ui_ops.overFrom(nodes)];
    try ui_ops.appendNodes(self.allocator, own, out);
    motion_ops.move(self, instance, own, out.items[base..], width, height);
}

/// What stands over every screen of these that are shown: what is in the hand last, over
/// the tooltips somebody pinned.
fn appendOver(self: *Session, shown: []const *ui.Instance, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    for ([_]bool{ false, true }) |is_hand| for (shown) |instance| {
        const holds = if (instance.view.carried) |carried| carried.world == &instance.world else false;
        if (holds != is_hand) continue;
        if (!holds and instance.view.popup == null and !instance.view.tips.areAny()) continue;
        const nodes = try screenNodes(self, instance, width, height);
        const base = out.items.len;
        const over = ui_ops.overFrom(nodes);
        try ui_ops.appendPart(self.allocator, nodes, over, out);
        motion_ops.move(self, instance, nodes[over..], out.items[base..], width, height);
    };
}

/// One frame of the UI: the pause key, the focus walk, the clicks, and
/// whatever the rows that ran asked for.
pub fn tickScreens(self: *Session) void {
    // A rollback plays old ticks again. What was pressed in a menu then is done,
    // and no screen's rows hear anything twice.
    if (self.resimulating) return;
    caughtUp(self);
    // A settings page that waits for a key gets every key there is: Esc is its
    // way out, not the pause menu's.
    const is_listening = settings_page_ops.isListening(self);
    // Escape closes the list that is open, answers a question with no, puts back what is in
    // the hand, a thing or a window, takes down the tooltip that was pinned last, then the
    // window a player has open, before it is the pause key.
    const has_folded = !is_listening and (foldPopup(self) or question_ops.refuse(self) or carry_ops.putBack(self) or window_ops.putBack(self) or unpinTip(self));
    const pause_pressed = is_listening or has_folded or closeWindow(self) or togglePauseScreen(self);
    // The keyboard for a pad is there before anybody is asked who has the keys.
    const has_come_up = keyboard_ops.tick(self);
    if (!is_listening and self.screen_state.hands.next()) _ = self.screens.turn();
    // Read once per stepped frame, screen or no screen: the held
    // directions and the pointer's last position have to keep counting
    // while nothing takes input, or the first frame of the next menu would
    // see a stale hold and a pointer that "moved" from where it was an
    // hour ago.
    const keys_to = self.screens.keys();
    var input = lost_pad_ops.swallow(self, settings_page_ops.swallow(self, screenInput(self, keys_to)));
    if (has_come_up) input.dropPresses();
    if (has_folded) input.back = false;
    carry_ops.tick(self, &input);
    const front = self.screens.front();
    const pointer_to = if (input.pointer) |at| hands_ops.pointedAt(self, at) else front;
    const typed_in = self.screens.typingIn();
    if (typed_in) |instance| {
        // A pad's way back leaves the field, and goes no further.
        if (input.back) instance.stopTyping();
        input.back = false;
        // So does a press on another window, or on the game. The keyboard for a pad
        // types into it, whoever presses its keys.
        const is_on_keyboard = if (pointer_to) |under| under.keyboard != null else false;
        if (input.click and !is_on_keyboard) {
            self.screen_state.typing.is_pad = false;
            if (pointer_to != instance) instance.stopTyping();
        }
    }
    var back = input.back;
    // A Button's rows get the hooks a game entity's rows get.
    var outcome = ui.stack.Outcome{ .hooks = .{
        .sound = .{ .ctx = self, .call = audio_ops.playReactionSound },
        .rumble = .{ .ctx = self, .call = input_ops.reactionRumble },
        .pad_light = .{ .ctx = self, .call = pad_ops.reactionLight },
        .cue = .{ .ctx = self, .call = cue_ops.playRow },
        .tables = &self.screen_state.tables,
        .told = .{ .ctx = self, .call = ui_ops.tellScripts },
        .typist = .{ .ctx = self, .call = keyboard_ops.typeRow },
        .asker = .{ .ctx = self, .call = question_ops.askRow },
        .sources = .{ .game = &self.world, .registry = &self.registry, .strings = &self.strings, .extra = gameflow_ops.bindingSource(self), .time = self.elapsed },
        .match_told = matchGuard(self),
    } };
    for (self.screens.shown()) |instance| {
        // Begin, emit, drain — in that order, always (`ui.stack.beginFrame`
        // says what happens when it is not).
        ui.stack.beginFrame(instance);
        // A save written or deleted since the last frame is in the slot
        // pickers BEFORE the input walks them, so the first focus of a
        // title that just gained a Continue is the Continue.
        refreshSaveSlots(self, instance);
        _ = instance.view.step();
        motion_ops.step(self, instance);
        const nodes = screenNodes(self, instance, self.ui_width, self.ui_height) catch continue;
        const has_keys = instance == keys_to;
        const has_pointer = instance == pointer_to;
        if (has_keys or has_pointer or instance == typed_in or instance.interactive != .none) {
            // Each screen gets what is its: the pointer the one it is on, the
            // keys the one that has the focus, and the others hands at rest,
            // so that what was lit or held there is let go.
            var screen_input = input;
            if (!has_keys) screen_input.dropKeys();
            if (!has_pointer) screen_input.dropPointer();
            screen_input.scale = scaleOf(self, instance);
            screen_input.typed = if (instance == typed_in) input.typed else null;
            screen_input.wraps = instance.keyboard != null;
            var edges: [ui.window_input.max_others]ui.windows.Box = undefined;
            screen_input.others = window_ops.edgesFor(self, instance, &edges);
            // A focused setting takes left and right (and a click on a
            // volume) before the focus walk does (docs/UI.md -> "Options").
            if (instance.view.popup == null) gameflow_ops.settingInput(self, instance, nodes, &screen_input);
            if (instance == front) settings_page_ops.takeInput(self, instance, nodes, &screen_input);
            if (has_keys) back = screen_input.back;
            ui.stack.handleInput(
                instance,
                nodes,
                screen_input,
                &self.registry,
                &self.world,
                &self.bus,
                &outcome,
            );
            if (has_keys) read_aloud_ops.look(self, instance, nodes);
        } else {
            ui.stack.run(instance, &self.registry, &self.world, &self.bus, &outcome);
        }
    }
    self.screens.stepLeaving();
    typing_ops.finish(self);
    if (keys_to == null) read_aloud_ops.look(self, null, &.{});
    if (!isKnobHeld(self)) gameflow_ops.writeMoved(self);
    // A row on a screen is this person's press.
    for (outcome.requestedScreens()) |request| perform(self, request, showOwn, .closed);
    if (outcome.quit) self.quit_requested = true;
    for (outcome.requestedScenes()) |*request| tick_ops.queueScene(self, request);
    for (outcome.requestedLevels()) |request| gameflow_ops.queue(self, request);
    if (outcome.requestedSave()) |request| save_ops.performRequestedSave(self, request);
    if (outcome.requestedNet()) |request| net_ops.performNetRequest(self, request);
    // A slot picker's confirmed Delete: the same op `zigame` and the agent
    // call, so the file goes and every picker refreshes on the next pass.
    if (outcome.requestedDelete()) |slot| self.ops().deleteSave(slot) catch |err| {
        log.warn("slot picker: cannot delete \"{s}\" ({s})", .{ slot, @errorName(err) });
    };
    // `ui_back` backs out of the pause menu (B / Circle, Backspace). Not on
    // the frame the pause action was pressed: Esc is both, and the press
    // that opens the menu must not also close it.
    // A menu opened over another (options over the title or the pause
    // menu, the level select, the credits) goes back to it — on Esc too,
    // though Esc is also the pause key: a pause press over a menu toggles
    // nothing (docs/UI.md -> "`ui_back` on a menu over a menu").
    const backed = settings_page_ops.goBack(self, back) or (back and gameflow_ops.backOutOfMenu(self));
    if (back and !backed and !pause_pressed) backOutOfPause(self);
    keyboard_ops.settle(self);
    question_ops.settle(self);
    carry_ops.settle(self);
    window_ops.settle(self);
}

/// The scene's pause screen, taken down by `ui_back` when it is the front
/// screen. Any other menu (the title, game over) is where back goes
/// nowhere: nothing is behind it to go back to.
fn backOutOfPause(self: *Session) void {
    const listed = components.screens_mod.find(&self.world) orelse return;
    const screen = listed.getPauseScreen();
    if (screen.len == 0) return;
    const front = self.screens.front() orelse return;
    if (!std.mem.eql(u8, front.name(), screen)) return;
    _ = hideOwn(self, screen);
}

/// Back closes the list a drop-down opened, and does nothing else then.
fn foldPopup(self: *Session) bool {
    if (self.resimulating) return false;
    const instance = self.screens.popupIn() orelse return false;
    const back = isBackOn(self, instance);
    if (back) instance.view.closePopup();
    return back;
}

/// Whether what stands over a screen is to go: Escape, and whatever else goes back while
/// the keys work that screen.
pub fn isBackOn(self: *Session, instance: *const ui.Instance) bool {
    const hands = &self.screen_state.hands;
    if (hands.escaped) return true;
    if (instance.captures_input) return MenuInput.of(self).pressed("ui_back");
    return instance == self.screens.keys() and hands.pressed(.back);
}

/// Back takes down the tooltip that was pinned last, and does nothing else then.
fn unpinTip(self: *Session) bool {
    if (self.resimulating or self.screens.typingIn() != null) return false;
    const instance = self.screens.pinnedIn() orelse return false;
    if (!isBackOn(self, instance)) return false;
    const tips = &instance.view.tips;
    tips.unpin(instance.view.allocator, tips.pinned.items.len - 1);
    instance.view.touch();
    return true;
}

/// Whether a slider is being dragged: what it changes is written when that is over.
fn isKnobHeld(self: *const Session) bool {
    for (self.screens.shown()) |instance| if (instance.view.hold.kind == .knob) return true;
    return false;
}

/// **Back closes the window the player opened over the running game**, the
/// topmost first (docs/UI.md -> "Windows over a running game"): Escape, and with
/// the focus in it whatever else goes back (B, Backspace). True when one went, and
/// then the same press pauses nothing.
fn closeWindow(self: *Session) bool {
    if (self.resimulating or self.screens.capturesInput()) return false;
    const window = self.screens.window() orelse return false;
    const hands = &self.screen_state.hands;
    const back = hands.escaped or (window == self.screens.keys() and hands.pressed(.back));
    if (!back) return false;
    var name: [ui.stack.max_name_len]u8 = undefined;
    const length = window.name().len;
    @memcpy(name[0..length], window.name());
    return hideOwn(self, name[0..length]);
}

/// The pause screen the scene names, toggled by the action it names.
/// True when the pause action was pressed this frame, whether or not it
/// toggled anything (`ui_back` must not act on the same press).
fn togglePauseScreen(self: *Session) bool {
    const listed = components.screens_mod.find(&self.world) orelse return false;
    const screen = listed.getPauseScreen();
    if (screen.len == 0) return false;
    // A pad's Start says that a text is done.
    if (self.screens.typingIn() != null) return false;
    if (!story_ops.pausePressed(self, MenuInput.of(self).pressed(listed.pauseAction()))) return false;
    // The pause screen is the GAME's. A menu that already has the input —
    // the title, game over — is not paused over: Esc on the title put the
    // pause menu on top of it, and Resume dropped the player back onto the
    // title (live drive, 2026-09-24). The pause screen itself, at the
    // front, is what the same action takes down.
    if (self.screens.front()) |front| {
        if (!std.mem.eql(u8, front.name(), screen)) return true;
    }
    showOwn(self, screen, true) catch |err| {
        log.warn("pause screen \"{s}\": {s}", .{ screen, @errorName(err) });
    };
    return true;
}

/// **Whose buttons work the menus and the pause key**: every player at this
/// machine, so either of two people at two controllers may pause. In a network
/// match slot 1 is the host's, and a client reads its own slot. (The pointer
/// and its button stay on slot 1, where the window delivers them.)
pub const MenuInput = struct {
    session: *Session,
    first: u8,
    last: u8,
    /// Who holds the raw keys: in a match this machine's are fed to the first
    /// slot, whichever slot the match gave it.
    keys_first: u8,
    keys_last: u8,

    pub fn of(self: *Session) MenuInput {
        if (controller_ops.matchPlayer(self)) |player| return .{ .session = self, .first = player, .last = player, .keys_first = 1, .keys_last = 1 };
        const last = self.controllers.players;
        return .{ .session = self, .first = 1, .last = last, .keys_first = 1, .keys_last = last };
    }

    fn down(self: MenuInput, action: []const u8) bool {
        for (self.first..@as(usize, self.last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            if (snapshot.actionDown(action)) return true;
        }
        return false;
    }

    fn pressed(self: MenuInput, action: []const u8) bool {
        for (self.first..@as(usize, self.last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            if (snapshot.actionPressed(action)) return true;
        }
        return false;
    }

    /// Whether a key or a controller's button is down, by its own name.
    fn keyDown(self: MenuInput, name: []const u8) bool {
        for (self.keys_first..@as(usize, self.keys_last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            if (snapshot.isDown(name)) return true;
        }
        return false;
    }

    /// The same, when a window took it.
    pub fn keyHeld(self: MenuInput, name: []const u8) bool {
        for (self.keys_first..@as(usize, self.keys_last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            if (snapshot.isHeld(name)) return true;
        }
        return false;
    }

    fn keyPressed(self: MenuInput, name: []const u8) bool {
        for (self.keys_first..@as(usize, self.keys_last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            if (snapshot.pressed(name)) return true;
        }
        return false;
    }

    /// The player's who pushes it furthest.
    pub fn axis(self: MenuInput, name: []const u8) f32 {
        var most: f32 = 0;
        for (self.keys_first..@as(usize, self.keys_last) + 1) |slot| {
            const snapshot = self.session.playerInput(@intCast(slot)) orelse continue;
            const value = snapshot.axis(name);
            if (@abs(value) > @abs(most)) most = value;
        }
        return most;
    }

    /// Which of the four `ui_` directions are down (`navigation.Direction`).
    pub fn directions(self: MenuInput) [4]bool {
        return .{ self.down("ui_up"), self.down("ui_down"), self.down("ui_left"), self.down("ui_right") };
    }
};

/// **The mouse as a screen reads it**: where it is in the window's pixels, or
/// null outside it, whether it moved since the last step, and whether its main
/// button went down.
pub const Pointer = struct {
    at: ?[2]f32 = null,
    moved: bool = false,
    click: bool = false,

    /// Reads only; `screenInput` is what goes on to the next step. A press that a
    /// window over the game took is none here (`hands_ops`).
    pub fn of(self: *Session) Pointer {
        var pointer: Pointer = .{ .at = self.screen_state.hands.pointer };
        if (pointer.at) |at| {
            pointer.moved = if (self.ui_last_pointer) |last| last[0] != at[0] or last[1] != at[1] else true;
        }
        if (self.playerInput(MenuInput.of(self).first)) |snapshot| pointer.click = snapshot.pressed("Mouse1");
        return pointer;
    }
};

/// This frame's UI input, out of the same snapshots everything else reads.
/// Presses, not holds: a menu that walks 60 rows a second is unusable. A
/// direction is a press and then a slow repeat (`ui.navigation.Repeat`);
/// accept, back and the click are the frame they went down. Advances the
/// repeat and the pointer's history, so call it once per stepped frame.
///
/// A window over the running game (`keys_to` with no input captured) is walked by
/// what was taken for it (`hands_ops`): the sticks and the triggers are the game's.
fn screenInput(self: *Session, keys_to: ?*const ui.Instance) ui.stack.Input {
    if (self.scripts == null) return .{};
    const hands = &self.screen_state.hands;
    const menu = MenuInput.of(self);
    const over_game = if (keys_to) |screen| !screen.captures_input else false;
    // A rollback runs ticks again from the frames that were sent: what this
    // machine's own hands do waits for the tick that is new. So does what it types.
    const is_own = over_game or self.screens.typingIn() != null;
    if (self.resimulating) return .{
        .accept = !is_own and menu.pressed("ui_accept"),
        .back = !is_own and menu.pressed("ui_back"),
        .walks = !is_own,
        .tables = &self.screen_state.tables,
        .scale = ui.layout.scaleOf(&self.theme, self.ui_width, self.ui_height),
        .writer = value_ops.writerOf(self),
        .is_rerun = true,
    };
    defer hands.read(over_game);
    const pointer = hands.pointer;
    var moved = false;
    if (pointer) |point| {
        moved = if (self.ui_last_pointer) |last| last[0] != point[0] or last[1] != point[1] else true;
    }
    self.ui_last_pointer = pointer;
    const walk = self.ui_repeat.step(if (over_game) hands.directions() else menu.directions());
    const pages = self.screen_state.page_repeat.step(if (over_game) hands.turns() else .{
        menu.keyDown("PageUp") or menu.axis("lefttrigger") > trigger_pressed,
        menu.keyDown("PageDown") or menu.axis("righttrigger") > trigger_pressed,
        false,
        false,
    });
    return .{
        .up = walk[@backingInt(ui.navigation.Direction.up)],
        .down = walk[@backingInt(ui.navigation.Direction.down)],
        .left = walk[@backingInt(ui.navigation.Direction.left)],
        .right = walk[@backingInt(ui.navigation.Direction.right)],
        .accept = if (over_game) hands.pressed(.accept) else menu.pressed("ui_accept"),
        .back = if (over_game) hands.pressed(.back) else menu.pressed("ui_back"),
        .pointer = pointer,
        .pointer_moved = moved,
        .click = hands.clicked[0],
        .held = hands.down[0],
        .wheel = hands.wheel,
        .lean = if (over_game) pushesOf(hands.sticks[0..2]) else .{ pushOf(menu.axis("leftx")), pushOf(menu.axis("lefty")) },
        .stick = if (over_game) pushesOf(hands.sticks[2..4]) else .{ pushOf(menu.axis("rightx")), pushOf(menu.axis("righty")) },
        .page = @as(i8, @intFromBool(pages[1])) - @intFromBool(pages[0]),
        .edge = if (over_game) hands.edge() else @as(i8, @intFromBool(menu.keyPressed("End"))) - @intFromBool(menu.keyPressed("Home")),
        .tab = if (over_game) hands.tab() else tabOf(menu),
        .pin_click = hands.clicked[2],
        .pin = if (over_game) hands.pin() else menu.keyPressed(hands_ops.pin_button),
        .menu_click = hands.clicked[1],
        .menu = if (over_game) hands.menu() else asksFor(menu),
        .grab = if (over_game) hands.grab() else grabs(menu),
        .shift = menu.keyDown("Left Shift") or menu.keyDown("Right Shift") or self.screen_state.typing.shift,
        .typed = typing_ops.read(self),
        .is_arrows = menu.keyHeld("Up") or menu.keyHeld("Down") or menu.keyHeld("Left") or menu.keyHeld("Right"),
        .is_pad = self.screen_state.typing.is_pad,
        .tables = &self.screen_state.tables,
        .fonts = &self.screen_state.fonts,
        .scale = ui.layout.scaleOf(&self.theme, self.ui_width, self.ui_height),
        .room = .{ @floatFromInt(self.ui_width), @floatFromInt(self.ui_height) },
        .writer = value_ops.writerOf(self),
    };
}

/// The next page of a menu's tabs (1) or the one before (−1): the shoulder buttons,
/// Ctrl+Tab and Ctrl+Shift+Tab.
fn tabOf(menu: MenuInput) i8 {
    if (menu.keyPressed("rightshoulder")) return 1;
    if (menu.keyPressed("leftshoulder")) return -1;
    if (!menu.keyPressed("Tab")) return 0;
    if (!menu.keyDown("Left Ctrl") and !menu.keyDown("Right Ctrl")) return 0;
    return if (menu.keyDown("Left Shift") or menu.keyDown("Right Shift")) -1 else 1;
}

/// Whether the menu of what has the focus is asked for: north, the menu key, Shift+F10.
fn asksFor(menu: MenuInput) bool {
    for (hands_ops.menu_buttons) |name| if (menu.keyPressed(name)) return true;
    return menu.keyPressed("F10") and (menu.keyDown("Left Shift") or menu.keyDown("Right Shift"));
}

/// Whether what has the focus is to be taken into the hand: west, Ctrl+X.
fn grabs(menu: MenuInput) bool {
    if (menu.keyPressed(hands_ops.grab_button)) return true;
    return menu.keyPressed("X") and (menu.keyDown("Left Ctrl") or menu.keyDown("Right Ctrl"));
}

/// A trigger pulled this far is a page further.
const trigger_pressed: f32 = 0.5;
/// A stick that is only leaned on, or worn, scrolls nothing.
const stick_rest: f32 = 0.2;

fn pushesOf(stick: *const [2]f32) [2]f32 {
    return .{ pushOf(stick[0]), pushOf(stick[1]) };
}

/// How hard a stick scrolls: nothing at rest, gently when it is leaned on.
fn pushOf(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    const push = @min((@abs(value) - stick_rest) / (1 - stick_rest), 1);
    return if (push <= 0) 0 else std.math.sign(value) * push * push;
}

/// Whether an action reaches a screen even while one has the input. The
/// six `ui_` ones do, and so does the pause action — otherwise a menu
/// could be opened and never closed.
pub fn isUiAction(action: []const u8) bool {
    if (std.mem.startsWith(u8, action, "ui_")) return true;
    return std.mem.eql(u8, action, "pause");
}

// ─── The ops ────────────────────────────────────────────────────────

/// The `showScreen` op: `Session.ops()` calls it through the vtable.
pub fn opShowScreen(ctx: *anyopaque, request: api.ShowScreenRequest) api.Error!void {
    const self = from(ctx);
    return showOwn(self, request.name, request.toggle);
}

/// The `hideScreen` op: `Session.ops()` calls it through the vtable.
pub fn opHideScreen(ctx: *anyopaque, request: api.HideScreenRequest) api.Error!void {
    const self = from(ctx);
    if (!hideOwn(self, request.name)) {
        const named = if (request.name.len == 0) "the front screen" else request.name;
        return fail("hide_screen: not shown", named, error.NotFound);
    }
}

/// `get_screens`: what the scene lists, then the files in `ui/` it does not
/// (they are shown by the file's name), and what is up.
pub fn opGetScreens(ctx: *anyopaque, allocator: Allocator) api.Error![]api.ScreenInfo {
    const self = from(ctx);
    var out: std.ArrayList(api.ScreenInfo) = .empty;
    errdefer {
        for (out.items) |row| freeScreenInfo(allocator, row);
        out.deinit(allocator);
    }
    const listed = components.screens_mod.find(&self.world);
    if (listed) |list| {
        for (list.rows()) |*row| {
            var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
            try appendScreenInfo(self, allocator, &out, row.getName(), row.resolvePath(&path_buffer), row.show_on_start);
        }
    }
    var files = screen_files.list(self.allocator, &self.project) catch return error.OutOfMemory;
    defer files.deinit();
    for (files.names) |name| {
        if (listed) |list| {
            if (list.showsFile(name)) continue;
        }
        var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "ui/{s}.json", .{name}) catch continue;
        try appendScreenInfo(self, allocator, &out, name, path, false);
    }
    return out.toOwnedSlice(allocator);
}

fn appendScreenInfo(self: *Session, allocator: Allocator, out: *std.ArrayList(api.ScreenInfo), name: []const u8, path: []const u8, on_start: bool) api.Error!void {
    try out.ensureUnusedCapacity(allocator, 1);
    const instance = self.screens.find(name);
    var focus: []const u8 = "";
    if (instance) |live| {
        if (live.world.getName(live.focus)) |focused| focus = focused;
    }
    // A screen that is not up still has to answer for its flags, or
    // `zigame screen ls` would say every one of them pauses the world.
    // Reading them costs one file per row, which for a menu-sized list
    // is cheaper than being wrong.
    var pauses = true;
    var captures = true;
    var layer: components.screen_mod.Layer = .screen;
    if (instance) |live| {
        pauses = live.pauses_world;
        captures = live.captures_input;
        layer = live.layer;
    } else if (openScratchScreen(self, name)) |cold| {
        defer closeScratchScreen(self, cold);
        pauses = cold.pauses_world;
        captures = cold.captures_input;
        layer = cold.layer;
    } else |_| {}
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    out.appendAssumeCapacity(.{
        .name = owned_name,
        .path = owned_path,
        .shown = instance != null,
        .show_on_start = on_start,
        .pauses_world = pauses,
        .captures_input = captures,
        .layer = @tagName(layer),
        .focus = try allocator.dupe(u8, focus),
    });
}

/// Free a `get_screens` result.
pub fn freeScreens(allocator: Allocator, rows: []const api.ScreenInfo) void {
    for (rows) |row| freeScreenInfo(allocator, row);
    if (rows.len != 0) allocator.free(rows);
}

fn freeScreenInfo(allocator: Allocator, row: api.ScreenInfo) void {
    allocator.free(row.name);
    allocator.free(row.path);
    allocator.free(row.focus);
}

/// `screen_layout`: one screen measured for a window, plus what the layout
/// rules make of it (docs/TESTING.md -> "The UI dump and lint").
pub fn opScreenLayout(ctx: *anyopaque, allocator: Allocator, request: api.ScreenLayoutRequest) api.Error!api.ScreenLayout {
    const self = from(ctx);
    if (request.width == 0 or request.height == 0) {
        return fail("screen_layout", "size must be at least 1x1", error.InvalidField);
    }
    const held = if (request.language.len == 0) null else try language_ops.heldOf(self, "screen_layout", request.language);
    const spoken = if (held) |language| language_ops.hold(self, language) else null;
    defer if (held != null) {
        _ = language_ops.hold(self, spoken);
    };
    // A screen that is UP is measured as it is, with its focus and its
    // resolved bindings. One that is not is loaded into a scratch world and
    // measured cold — which is how an agent checks the game-over screen at
    // 800x600 without putting it in front of the player.
    var scratch: ?*ui.Instance = null;
    defer if (scratch) |temporary| closeScratchScreen(self, temporary);
    const instance = blk: {
        if (request.screen.len != 0) {
            if (self.screens.find(request.screen)) |live| break :blk live;
            scratch = try openScratchScreen(self, request.screen);
            break :blk scratch.?;
        }
        break :blk self.screens.front() orelse self.screens.top() orelse
            return fail("screen_layout", "no screen is up", error.NotFound);
    };
    const nodes = try nodesFor(self, instance, request.width, request.height, if (scratch == null) .player else .measure);
    var findings = ui.dump.lint(self.allocator, nodes, instance.path()) catch return error.OutOfMemory;
    defer findings.deinit();

    // Built in an arena and copied out whole, so that a failure half way frees
    // nothing twice.
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var widgets: std.ArrayList(api.ScreenWidget) = .empty;
    var lists: std.ArrayList(api.ScreenList) = .empty;
    // Rows come in their order, so the first one of a list that is met is the first in sight.
    var firsts: std.AutoHashMapUnmanaged(ui.layout.Entity, u32) = .empty;
    for (nodes) |*node| {
        if (node.leaves) continue;
        const in_row = node.isInRow();
        if (in_row) {
            const first = try firsts.getOrPutValue(arena, node.list, node.row);
            if (first.value_ptr.* != node.row and !request.detail) continue;
        }
        if (node.kind == .list) try lists.append(arena, listOf(self, instance, node, nodes));
        if (!request.detail and isOnlyDrawn(node.part)) continue;
        var words: [512]u8 = undefined;
        try widgets.append(arena, .{
            .entity = node.entity,
            .kind = node.kind.componentName(),
            .part = if (node.part == .none) "" else @tagName(node.part),
            .row = if (in_row) node.row_index + 1 else 0,
            .name = node.name,
            .x = node.rect.x,
            .y = node.rect.y,
            .w = node.rect.w,
            .h = node.rect.h,
            // Which button is drawn in it is this machine's own: its name is said.
            .text = if (ui.button_run.has(node.text)) try arena.dupe(u8, ui.button_run.plain(node.text, player_ops.words(self), &words)) else node.text,
            .value = if (ui.value_layout.isOne(node.kind) or node.kind == .model) try heldBy(self, arena, instance, node) else node.leads_to,
            .fill = node.fill,
            .fill_w = node.fill_rect.w,
            .focused = node.focused,
            .focusable = node.focusable,
            .radius = node.radius,
        });
    }
    return copyLayout(allocator, .{
        .screen = instance.name(),
        .width = request.width,
        .height = request.height,
        .widgets = widgets.items,
        .lists = lists.items,
        .findings = &.{},
    }, findings.items);
}

/// A piece that says nothing its widget does not: a slider's knob, a tick box's box.
fn isOnlyDrawn(part: ui.layout.Part) bool {
    return switch (part) {
        .track, .filled, .knob, .box, .picture, .window_grip => true,
        else => false,
    };
}

/// What a slider, a tick box, tabs or a drop-down holds, in words.
fn heldBy(self: *Session, arena: Allocator, instance: *ui.Instance, node: *const ui.layout.Node) error{OutOfMemory}![]const u8 {
    var buffer: [ui.words.value_room]u8 = undefined;
    const value = value_ops.read(self, instance, node.entity, if (node.isInRow()) node.row else 0, &buffer) orelse return "";
    var out: std.Io.Writer.Allocating = .init(arena);
    value.write(&out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// What the list drawn at `at` shows, in numbers.
pub fn listOf(self: *Session, instance: *ui.Instance, at: *const ui.layout.Node, nodes: []const ui.layout.Node) api.ScreenList {
    const list = instance.world.getComponent(at.entity, components.List).?;
    var out = api.ScreenList{
        .name = at.name,
        .items = list.getItems(),
        .rows = null,
        .shown = 0,
        .first = 0,
        .last = 0,
        .chosen = 0,
        .sort = list.getSort(),
    };
    const set = self.screen_state.tables.find(list.getItems()) orelse return out;
    out.rows = @intCast(set.count());
    const held = instance.view.lists.get(at.entity);
    if (held) |live| {
        out.shown = @intCast(live.order.items.len);
        out.chosen = @intCast(live.selected.count());
        out.sort = live.sortNow();
    }
    for (nodes) |*node| {
        if (node.part != .row or node.entity != at.entity) continue;
        // (One in another list's row is there for each of those, and shows as much as it draws.)
        if (&nodes[node.parent orelse continue] != at) continue;
        if (held == null) out.shown += 1;
        if (!isInSight(node)) continue;
        if (out.first == 0) out.first = node.row_index + 1;
        out.last = node.row_index + 1;
    }
    return out;
}

/// Whether half of a row can be seen, or it takes up half of what can.
fn isInSight(row: *const ui.layout.Node) bool {
    const clip = row.clip orelse return true;
    return row.rect.meet(clip).h * 2 >= @min(row.rect.h, clip.h);
}

/// `laid` and `findings` as the caller's own.
fn copyLayout(allocator: Allocator, laid: api.ScreenLayout, findings: []const ui.dump.Finding) error{OutOfMemory}!api.ScreenLayout {
    var out = api.ScreenLayout{ .screen = "", .width = laid.width, .height = laid.height, .widgets = &.{}, .findings = &.{} };
    errdefer freeScreenLayout(allocator, out);
    out.screen = try allocator.dupe(u8, laid.screen);
    out.widgets = try allocator.alloc(api.ScreenWidget, laid.widgets.len);
    // Nothing that is not there yet is ever freed.
    for (out.widgets, laid.widgets) |*widget, given| {
        widget.* = given;
        widget.kind = "";
        widget.name = "";
        widget.text = "";
        widget.value = "";
    }
    for (out.widgets, laid.widgets) |*widget, given| {
        widget.kind = try allocator.dupe(u8, given.kind);
        widget.name = try allocator.dupe(u8, given.name);
        widget.text = try allocator.dupe(u8, given.text);
        widget.value = try allocator.dupe(u8, given.value);
    }
    out.lists = try allocator.alloc(api.ScreenList, laid.lists.len);
    for (out.lists, laid.lists) |*list, given| {
        list.* = given;
        list.name = "";
        list.items = "";
        list.sort = "";
    }
    for (out.lists, laid.lists) |*list, given| {
        list.name = try allocator.dupe(u8, given.name);
        list.items = try allocator.dupe(u8, given.items);
        list.sort = try allocator.dupe(u8, given.sort);
    }
    out.findings = try allocator.alloc(api.LayoutFinding, findings.len);
    @memset(out.findings, .{ .rule = "", .severity = "", .widget = "", .detail = "" });
    for (out.findings, findings) |*finding, given| {
        finding.rule = try allocator.dupe(u8, @tagName(given.rule));
        finding.severity = try allocator.dupe(u8, given.severity.text());
        finding.widget = try allocator.dupe(u8, given.widget);
        finding.detail = try allocator.dupe(u8, given.message);
    }
    return out;
}

/// Load a screen that is not up into a world of its own, for measuring.
/// The caller closes it with `closeScratchScreen`.
pub fn openScratchScreen(self: *Session, name: []const u8) api.Error!*ui.Instance {
    if (join_ops.isEngineScreen(self, name)) return join_ops.openScratch(self);
    if (keyboard_ops.isEngineScreen(self, name)) return keyboard_ops.openScratch(self);
    if (question_ops.isEngineScreen(self, name)) return question_ops.openScratch(self);
    if (settings_page_ops.isEngineScreen(self, name)) return settings_page_ops.openScratch(self, name);
    if (lost_pad_ops.isEngineScreen(self, name)) return lost_pad_ops.openScratch(self);
    if (talk_ops.screen.isMeant(self, name)) return talk_ops.openScratch(self);
    if (quest_ops.screen.isMeant(self, name)) return quest_ops.openScratch(self);
    var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    const path = screenPath(self, name, &path_buffer) orelse
        return fail("screen_layout: no row in the scene's Screens and no file ui/<name>.json for", name, error.NotFound);

    const instance = try self.allocator.create(ui.Instance);
    errdefer self.allocator.destroy(instance);
    instance.* = .init(self.allocator);
    errdefer instance.deinit();
    instance.setName(name);
    instance.setPath(path);
    const absolute = self.project.resolve(self.allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return fail("screen_layout: path escapes the project", path, error.IoFailed),
    };
    defer self.allocator.free(absolute);
    var diag = serialization.Diag{};
    serialization.loadSceneDiag(self.allocator, &instance.world, &self.registry, absolute, &diag) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => fail("screen_layout: no such file", path, error.NotFound),
            else => fail("screen_layout", path, error.InvalidJson),
        };
    };
    instance.adopt();
    instance.setName(name);
    if (std.mem.eql(u8, name, keyboard_ops.screen_name)) keyboard_ops.dress(self, instance);
    // Cold, but not blank: a bar bound to the player's health reads the
    // real number and a slot picker lists the real saves, so what is
    // measured is what would be drawn.
    refreshSaveSlots(self, instance);
    ui.bindings.resolve(&instance.world, ui_ops.sourcesOf(self, &instance.world, &instance.view));
    return instance;
}

/// Close what `openScratchScreen` opened.
pub fn closeScratchScreen(self: *Session, instance: *ui.Instance) void {
    instance.deinit();
    self.allocator.destroy(instance);
}

/// Free a `screen_layout` result.
pub fn freeScreenLayout(allocator: Allocator, laid: api.ScreenLayout) void {
    allocator.free(laid.screen);
    for (laid.widgets) |widget| {
        allocator.free(widget.kind);
        allocator.free(widget.name);
        allocator.free(widget.text);
        allocator.free(widget.value);
    }
    allocator.free(laid.widgets);
    for (laid.lists) |list| {
        allocator.free(list.name);
        allocator.free(list.items);
        allocator.free(list.sort);
    }
    allocator.free(laid.lists);
    for (laid.findings) |finding| {
        allocator.free(finding.rule);
        allocator.free(finding.severity);
        allocator.free(finding.widget);
        allocator.free(finding.detail);
    }
    allocator.free(laid.findings);
}
