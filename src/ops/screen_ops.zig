//! **A game's screens** (docs/UI.md): the stack of shown screens, the start
//! and pause screens, the screens' input and bindings, their layout for a
//! window size, and the `show_screen` / `hide_screen` / `get_screens` /
//! `screen_layout` ops. `Session` keeps the public ones as methods and wires
//! the ops into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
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
const reactions_mod = @import("../components/reactions.zig");
const input_map = @import("../runtime/input_map.zig");
const ui = @import("../ui/mod.zig");
const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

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
        // These two are up for as long as the engine asks a player something.
        if (join_ops.isEngineScreen(self, instance.name()) or lost_pad_ops.isEngineScreen(self, instance.name())) continue;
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
    self.quit_requested = false;
    self.cursor_locked = false;
    self.cursor_visible = true;
    self.ui_repeat.reset();
    self.ui_last_pointer = null;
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
        if (!instance.captures_input) self.overlays_at_load.add(instance.name());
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
    // `controls` and `accessibility` the game does not list are the engine's.
    if (settings_page_ops.isEngineScreen(self, name)) return settings_page_ops.show(self, name);
    if (lost_pad_ops.isEngineScreen(self, name)) {
        _ = try lost_pad_ops.showEngine(self);
        return;
    }
    const listed = components.screens_mod.find(&self.world) orelse
        return fail("show_screen", "this scene has no Screens component", error.NotFound);
    const row = listed.find(name) orelse
        return fail("show_screen: no screen called", name, error.NotFound);
    var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    const path = row.resolvePath(&path_buffer);

    const instance = self.screens.push(name, path) catch |err| switch (err) {
        error.TooManyScreens => return fail("show_screen", "too many screens are up at once", error.InvalidField),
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
    self.screens.sort();
    ui.stack.announce(instance, components.screen_mod.shown_event);
    resolveScreenBindings(self);
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_shown\",\"screen\":{f}}}", .{std.json.fmt(name, .{})});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.shown_event, name);
}

/// `showScreenNamed` for the person at this machine: their pause key, a button
/// they pressed, a tool. In a network match the screen is theirs alone.
fn showOwn(self: *Session, name: []const u8, toggle: bool) api.Error!void {
    // One that is up already stays whose it is.
    if (self.screens.isShown(name)) {
        if (toggle) _ = hideScreenNamed(self, name);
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
    var target = name;
    if (target.len == 0) {
        const front = self.screens.front() orelse blk: {
            if (self.screens.count == 0) return false;
            break :blk self.screens.shown()[self.screens.count - 1];
        };
        target = front.name();
    }
    var owned: [ui.stack.max_name_len + 1]u8 = undefined;
    const length = @min(target.len, ui.stack.max_name_len);
    @memcpy(owned[0..length], target[0..length]);
    const screen_name = owned[0..length];
    if (self.screens.find(screen_name)) |instance| {
        ui.stack.announce(instance, components.screen_mod.hidden_event);
        // Drain any `screen_hidden` reaction rows on the screen before removing it.
        var outcome = ui.stack.Outcome{};
        ui.stack.runFrame(instance, &self.registry, &self.world, &self.bus, &outcome);
    }
    if (!self.screens.remove(screen_name)) return false;
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_hidden\",\"screen\":{f}}}", .{std.json.fmt(screen_name, .{})});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.hidden_event, screen_name);
    return true;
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

/// Find a widget entity by name inside `screen_name` (or across all shown screens
/// front-to-back when `screen_name` is empty).
fn findScreenWidget(self: *Session, screen_name: []const u8, widget_name: []const u8) ?struct { instance: *ui.Instance, entity: Entity } {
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

/// `zigame.ui.set_text([screen,] widget, text)` — mutate a `Text` or `Button` inside a shown screen.
pub fn scriptUiSetText(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, text: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    if (hit.instance.world.getComponentMut(hit.entity, components.Text)) |widget| {
        widget.setText(text);
        return true;
    }
    if (hit.instance.world.getComponentMut(hit.entity, components.Button)) |btn| {
        btn.setLabel(text);
        return true;
    }
    return false;
}

/// `zigame.ui.get_text([screen,] widget)` — read a `Text` or `Button`'s displayed string.
pub fn scriptUiGetText(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, buf: []u8) ?[]const u8 {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return null;
    var text: []const u8 = if (hit.instance.world.getComponent(hit.entity, components.Text)) |widget|
        widget.getText()
    else if (hit.instance.world.getComponent(hit.entity, components.Button)) |btn|
        btn.getText()
    else
        return null;
    // Which button is drawn in it is this machine's own, and a script plays on
    // every machine of a match and in a replay: it reads what was written.
    if (ui.button_run.has(text)) text = if (hit.instance.world.getComponent(hit.entity, components.Text)) |widget|
        widget.getTemplate()
    else
        hit.instance.world.getComponent(hit.entity, components.Button).?.getLabel();
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// `zigame.ui.set_visible([screen,] widget, visible)` — toggle widget visibility.
pub fn scriptUiSetVisible(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, visible: bool) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    if (hit.instance.world.getComponentMut(hit.entity, components.Panel)) |w| {
        w.visible = visible;
        return true;
    }
    if (hit.instance.world.getComponentMut(hit.entity, components.Text)) |w| {
        w.visible = visible;
        return true;
    }
    if (hit.instance.world.getComponentMut(hit.entity, components.Button)) |w| {
        w.visible = visible;
        return true;
    }
    if (hit.instance.world.getComponentMut(hit.entity, components.Bar)) |w| {
        w.visible = visible;
        return true;
    }
    if (hit.instance.world.getComponentMut(hit.entity, components.Image)) |w| {
        w.visible = visible;
        return true;
    }
    return false;
}

/// `zigame.ui.set_image([screen,] widget, texture)` — swap an `Image` widget's texture path.
pub fn scriptUiSetImage(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, texture: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    const img = hit.instance.world.getComponentMut(hit.entity, components.Image) orelse return false;
    img.setTexture(texture);
    return true;
}

/// `zigame.ui.set_bar([screen,] widget, value [, max])` — update a `Bar` widget's fill.
pub fn scriptUiSetBar(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8, value: f32, max_val: ?f32) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    const bar = hit.instance.world.getComponentMut(hit.entity, components.Bar) orelse return false;
    bar.value = value;
    if (max_val) |m| bar.max = m;
    // Clear any source binding and mark resolved so `ui.bindings.resolve` preserves scripted values.
    bar.source_len = 0;
    bar.source[0] = 0;
    bar.resolved = true;
    return true;
}

/// `zigame.ui.set_focus([screen,] widget)` — move keyboard/gamepad focus to `widget`.
pub fn scriptUiSetFocus(ctx: *anyopaque, screen_name: []const u8, widget_name: []const u8) bool {
    const self = from(ctx);
    const hit = findScreenWidget(self, screen_name, widget_name) orelse return false;
    hit.instance.focus = hit.entity;
    hit.instance.focus_seeded = true;
    return true;
}

/// `zigame.ui.fade(alpha [, duration [, color]])` — set or fade the full-screen overlay curtain.
pub fn scriptUiFade(ctx: *anyopaque, target_alpha: f32, duration: f32, color: ?[4]f32) void {
    const self = from(ctx);
    self.scene_fade.fadeTo(target_alpha, duration, color);
}

/// Perform what a reaction row in the world asked for, once the frame is over.
pub fn performScreenRequest(self: *Session, request: reactions_mod.ScreenRequest) void {
    perform(self, request, showScreenNamed);
}

fn perform(self: *Session, request: reactions_mod.ScreenRequest, show: *const fn (*Session, []const u8, bool) api.Error!void) void {
    const name = request.getName();
    switch (request.kind) {
        .show => show(self, name, false) catch |err| {
            log.warn("show_screen \"{s}\": {s}", .{ name, @errorName(err) });
        },
        .hide => _ = hideScreenNamed(self, name),
        .toggle => show(self, name, true) catch |err| {
            log.warn("toggle_screen \"{s}\": {s}", .{ name, @errorName(err) });
        },
    }
}

/// What every widget shows this frame: `@key`, `{variable}` and a `Bar`'s
/// source, resolved against the GAME's world.
pub fn resolveScreenBindings(self: *Session) void {
    for (self.screens.shown()) |instance| {
        refreshSaveSlots(self, instance);
        ui.bindings.resolve(&instance.world, .{
            .game = &self.world,
            .registry = &self.registry,
            .strings = &self.strings,
            .extra = gameflow_ops.bindingSource(self),
        });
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
    instance.focus = ui.save_slots.refresh(&instance.world, .{
        .slots = slots[0..count],
        .revision = self.saves_revision,
        .strings = &self.strings,
    }, instance.focus) catch |err| {
        log.warn("saved games not shown ({s})", .{@errorName(err)});
        return;
    };
}

/// Lay one screen out for a window size. The nodes borrow from the
/// screen's world, so they are valid until it changes.
pub fn layoutScreen(self: *Session, instance: *ui.Instance, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    if (width == 0 or height == 0) return;
    var window: Window = .{ .instance = instance, .theme = &self.theme, .wide = @as(f32, @floatFromInt(width)) / ui.layout.scaleFor(height) };
    var options: ui.layout.Options = .{
        .width = width,
        .height = height,
        .theme = &self.theme,
        .focus = instance.focus,
        // Nothing in this tier has a font. The synthetic advance is
        // deterministic, which is what a test and a lint need; a host that
        // draws with dvui measures with its own (docs/UI.md).
        .measure = ui.layout.syntheticMeasure(),
    };
    options.enlarged = try enlargedFor(self, &window, options);
    try ui.layout.layout(self.allocator, &instance.world, options, out);
}

/// **How much larger than its maker drew it a screen is shown**: what the
/// player asked for, as far as everything on it stays whole (`ui/enlarge.zig`).
/// Looked for from the top when the window or their wish is another; while the
/// screen is up it only ever gets smaller, so a word that grows by a letter and
/// loses it again does not move the page back and forth.
fn enlargedFor(self: *Session, window: *Window, options: ui.layout.Options) error{OutOfMemory}!f32 {
    const instance = window.instance;
    const wanted = player_ops.textSize(self);
    if (!(wanted > 1)) {
        instance.enlarged_for = null;
        instance.enlarged = 1;
        _ = window.prepare(1);
        return 1;
    }
    const known = if (instance.enlarged_for) |last| last.width == options.width and last.height == options.height and last.wanted == wanted else false;
    instance.enlarged = try ui.enlarge.fitting(self.allocator, &instance.world, options, if (known) instance.enlarged else wanted, .{ .ctx = window, .call = Window.call });
    instance.enlarged_for = .{ .width = options.width, .height = options.height, .wanted = wanted };
    return instance.enlarged;
}

/// The window a screen is laid out for, in the screen's own pixels: as wide as
/// it is, and as tall as every window is to a screen.
const Window = struct {
    instance: *ui.Instance,
    theme: *const ui.Theme,
    wide: f32,

    /// The engine's own screens go by it.
    fn prepare(self: *Window, larger: f32) bool {
        lost_pad_ops.fit(self.instance, self.wide / larger);
        return settings_page_ops.fit(self.instance, self.theme, self.wide / larger, ui.layout.reference_height / larger, larger);
    }

    fn call(ctx: *anyopaque, larger: f32) bool {
        const self: *Window = @ptrCast(@alignCast(ctx));
        return self.prepare(larger);
    }
};

/// **Every widget this frame shows, in paint order**, for a `width` x
/// `height` target: a UI scene's own layout (its bindings resolved) or,
/// in a game scene, every shown screen bottom to top with the subtitles over
/// the game's own, then a scene transition's fade over all of it. The one
/// presentation route: the GPU overlay (`gpu/screen_overlay.zig`) paints these
/// and the web page paints the same list (`web/ui_frame.zig`), so no host has
/// its own idea of where a button is. The nodes borrow from the worlds until
/// they change.
pub fn presentationNodes(self: *Session, width: u32, height: u32, out: *std.ArrayList(ui.layout.Node)) error{OutOfMemory}!void {
    if (ui.layout.rootOf(&self.world) != null) {
        ui.bindings.resolve(&self.world, .{ .registry = &self.registry, .strings = &self.strings });
        try ui.layout.layout(self.allocator, &self.world, .{ .width = width, .height = height, .theme = &self.theme }, out);
        try subtitle_ops.appendNodes(self, width, height, out);
    } else {
        // Under a screen that stops the game: its words wait there with it.
        var said = false;
        for (self.screens.shown()) |instance| {
            if (instance.pauses_world and !said) {
                try subtitle_ops.appendNodes(self, width, height, out);
                said = true;
            }
            try layoutScreen(self, instance, width, height, out);
        }
        if (!said) try subtitle_ops.appendNodes(self, width, height, out);
    }
    // A scene transition covers everything, screens included: last.
    if (scene_ops.fadeNode(self, width, height)) |fade| try out.append(self.allocator, fade);
}

/// One frame of the UI: the pause key, the focus walk, the clicks, and
/// whatever the rows that ran asked for.
pub fn tickScreens(self: *Session) void {
    // A rollback plays old ticks again. No save has the screens in it, so what
    // was pressed in a menu then is done.
    if (self.resimulating) return;
    // A settings page that waits for a key gets every key there is: Esc is its
    // way out, not the pause menu's.
    const pause_pressed = settings_page_ops.isListening(self) or togglePauseScreen(self);
    // Read once per stepped frame, screen or no screen: the held
    // directions and the pointer's last position have to keep counting
    // while nothing takes input, or the first frame of the next menu would
    // see a stale hold and a pointer that "moved" from where it was an
    // hour ago.
    const input = lost_pad_ops.swallow(self, settings_page_ops.swallow(self, screenInput(self)));
    var back = input.back;
    const front = self.screens.front();
    // A Button's rows get the hooks a game entity's rows get.
    var outcome = ui.stack.Outcome{ .hooks = .{
        .sound = .{ .ctx = self, .call = audio_ops.playReactionSound },
        .rumble = .{ .ctx = self, .call = input_ops.reactionRumble },
        .pad_light = .{ .ctx = self, .call = pad_ops.reactionLight },
        .cue = .{ .ctx = self, .call = cue_ops.playRow },
    } };
    for (self.screens.shown()) |instance| {
        // Begin, emit, drain — in that order, always (`ui.stack.beginFrame`
        // says what happens when it is not).
        ui.stack.beginFrame(instance);
        // A save written or deleted since the last frame is in the slot
        // pickers BEFORE the input walks them, so the first focus of a
        // title that just gained a Continue is the Continue.
        refreshSaveSlots(self, instance);
        self.ui_nodes.clearRetainingCapacity();
        layoutScreen(self, instance, self.ui_width, self.ui_height, &self.ui_nodes) catch continue;
        if (front == instance) {
            // A focused setting takes left and right (and a click on a
            // volume) before the focus walk does (docs/UI.md -> "Options").
            var screen_input = input;
            gameflow_ops.settingInput(self, instance, self.ui_nodes.items, &screen_input);
            settings_page_ops.takeInput(self, instance, self.ui_nodes.items, &screen_input);
            back = screen_input.back;
            ui.stack.handleInput(
                instance,
                self.ui_nodes.items,
                screen_input,
                &self.registry,
                &self.world,
                &self.bus,
                &outcome,
            );
            read_aloud_ops.look(self, instance, self.ui_nodes.items);
        } else {
            ui.stack.run(instance, &self.registry, &self.world, &self.bus, &outcome);
        }
    }
    if (front == null) read_aloud_ops.look(self, null, &.{});
    // A row on a screen is this person's press.
    for (outcome.requestedScreens()) |request| perform(self, request, showOwn);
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
    _ = hideScreenNamed(self, screen);
}

/// The pause screen the scene names, toggled by the action it names.
/// True when the pause action was pressed this frame, whether or not it
/// toggled anything (`ui_back` must not act on the same press).
fn togglePauseScreen(self: *Session) bool {
    const listed = components.screens_mod.find(&self.world) orelse return false;
    const screen = listed.getPauseScreen();
    if (screen.len == 0) return false;
    if (!MenuInput.of(self).pressed(listed.pauseAction())) return false;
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

    pub fn of(self: *Session) MenuInput {
        if (controller_ops.matchPlayer(self)) |player| return .{ .session = self, .first = player, .last = player };
        return .{ .session = self, .first = 1, .last = self.controllers.players };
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

    /// Which of the four `ui_` directions are down (`navigation.Direction`).
    pub fn directions(self: MenuInput) [4]bool {
        return .{ self.down("ui_up"), self.down("ui_down"), self.down("ui_left"), self.down("ui_right") };
    }
};

/// This frame's UI input, out of the same snapshots everything else reads.
/// Presses, not holds: a menu that walks 60 rows a second is unusable. A
/// direction is a press and then a slow repeat (`ui.navigation.Repeat`);
/// accept, back and the click are the frame they went down. Advances the
/// repeat and the pointer's history, so call it once per stepped frame.
fn screenInput(self: *Session) ui.stack.Input {
    const scripts = self.scripts orelse return .{};
    const pointer_snap = &scripts.input;
    const menu = MenuInput.of(self);
    var pointer: ?[2]f32 = null;
    const x = pointer_snap.axis(input_map.mouse_x_axis);
    const y = pointer_snap.axis(input_map.mouse_y_axis);
    if (pointer_snap.axis(input_map.mouse_inside_axis) > 0 or x != 0 or y != 0) pointer = .{ x, y };
    var moved = false;
    if (pointer) |point| {
        moved = if (self.ui_last_pointer) |last| last[0] != point[0] or last[1] != point[1] else true;
    }
    self.ui_last_pointer = pointer;
    const walk = self.ui_repeat.step(menu.directions());
    return .{
        .up = walk[@backingInt(ui.navigation.Direction.up)],
        .down = walk[@backingInt(ui.navigation.Direction.down)],
        .left = walk[@backingInt(ui.navigation.Direction.left)],
        .right = walk[@backingInt(ui.navigation.Direction.right)],
        .accept = menu.pressed("ui_accept"),
        .back = menu.pressed("ui_back"),
        .pointer = pointer,
        .pointer_moved = moved,
        .click = pointer_snap.pressed("Mouse1"),
    };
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
    if (!hideScreenNamed(self, request.name)) {
        const named = if (request.name.len == 0) "the front screen" else request.name;
        return fail("hide_screen: not shown", named, error.NotFound);
    }
}

/// `get_screens`: what the scene lists, and what is up.
pub fn opGetScreens(ctx: *anyopaque, allocator: Allocator) api.Error![]api.ScreenInfo {
    const self = from(ctx);
    const listed = components.screens_mod.find(&self.world) orelse
        return allocator.alloc(api.ScreenInfo, 0);
    const rows = listed.rows();
    var out = try allocator.alloc(api.ScreenInfo, rows.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| freeScreenInfo(allocator, row);
        allocator.free(out);
    }
    for (rows, 0..) |row, index| {
        var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
        const path = row.resolvePath(&path_buffer);
        const instance = self.screens.find(row.getName());
        var focus: []const u8 = "";
        if (instance) |live| {
            if (live.world.getName(live.focus)) |name| focus = name;
        }
        // A screen that is not up still has to answer for its flags, or
        // `zigame screen ls` would say every one of them pauses the world.
        // Reading them costs one file per row, which for a menu-sized list
        // is cheaper than being wrong.
        var pauses = true;
        var captures = true;
        if (instance) |live| {
            pauses = live.pauses_world;
            captures = live.captures_input;
        } else if (openScratchScreen(self, row.getName())) |cold| {
            defer closeScratchScreen(self, cold);
            pauses = cold.pauses_world;
            captures = cold.captures_input;
        } else |_| {}
        out[index] = .{
            .name = try allocator.dupe(u8, row.getName()),
            .path = try allocator.dupe(u8, path),
            .shown = instance != null,
            .show_on_start = row.show_on_start,
            .pauses_world = pauses,
            .captures_input = captures,
            .focus = try allocator.dupe(u8, focus),
        };
        filled = index + 1;
    }
    return out;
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
        break :blk self.screens.front() orelse {
            if (self.screens.count == 0) return fail("screen_layout", "no screen is up", error.NotFound);
            break :blk self.screens.shown()[self.screens.count - 1];
        };
    };
    // Measured on its own list: the session's scratch belongs to the tick.
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(self.allocator);
    layoutScreen(self, instance, request.width, request.height, &nodes) catch return error.OutOfMemory;

    var findings = ui.dump.lint(self.allocator, nodes.items, instance.path()) catch return error.OutOfMemory;
    defer findings.deinit();

    var out = api.ScreenLayout{
        .screen = try allocator.dupe(u8, instance.name()),
        .width = request.width,
        .height = request.height,
        .widgets = try allocator.alloc(api.ScreenWidget, nodes.items.len),
        .findings = try allocator.alloc(api.LayoutFinding, findings.items.len),
    };
    errdefer freeScreenLayout(allocator, out);
    for (nodes.items, 0..) |node, index| {
        var words: [512]u8 = undefined;
        out.widgets[index] = .{
            .entity = node.entity,
            .kind = try allocator.dupe(u8, node.kind.componentName()),
            .name = try allocator.dupe(u8, node.name),
            .x = node.rect.x,
            .y = node.rect.y,
            .w = node.rect.w,
            .h = node.rect.h,
            .text = try allocator.dupe(u8, ui.button_run.plain(node.text, player_ops.words(self), &words)),
            .fill = node.fill,
            .fill_w = node.fill_rect.w,
            .focused = node.focused,
            .focusable = node.focusable,
            .radius = node.radius,
        };
    }
    for (findings.items, 0..) |finding, index| {
        out.findings[index] = .{
            .rule = try allocator.dupe(u8, @tagName(finding.rule)),
            .severity = try allocator.dupe(u8, finding.severity.text()),
            .widget = try allocator.dupe(u8, finding.widget),
            .detail = try allocator.dupe(u8, finding.message),
        };
    }
    return out;
}

/// Load a screen that is not up into a world of its own, for measuring.
/// The caller closes it with `closeScratchScreen`.
fn openScratchScreen(self: *Session, name: []const u8) api.Error!*ui.Instance {
    if (join_ops.isEngineScreen(self, name)) return join_ops.openScratch(self);
    if (settings_page_ops.isEngineScreen(self, name)) return settings_page_ops.openScratch(self, name);
    if (lost_pad_ops.isEngineScreen(self, name)) return lost_pad_ops.openScratch(self);
    const listed = components.screens_mod.find(&self.world) orelse
        return fail("screen_layout", "this scene has no Screens component", error.NotFound);
    const row = listed.find(name) orelse
        return fail("screen_layout: no screen called", name, error.NotFound);
    var path_buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    const path = row.resolvePath(&path_buffer);

    const instance = try self.allocator.create(ui.Instance);
    errdefer self.allocator.destroy(instance);
    instance.* = .{
        .allocator = self.allocator,
        .world = World.init(self.allocator),
        .bus = components.EventBus.init(self.allocator),
    };
    errdefer {
        instance.bus.deinit();
        instance.world.deinit();
    }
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
    // Cold, but not blank: a bar bound to the player's health reads the
    // real number and a slot picker lists the real saves, so what is
    // measured is what would be drawn.
    refreshSaveSlots(self, instance);
    ui.bindings.resolve(&instance.world, .{
        .game = &self.world,
        .registry = &self.registry,
        .strings = &self.strings,
        .extra = gameflow_ops.bindingSource(self),
    });
    return instance;
}

fn closeScratchScreen(self: *Session, instance: *ui.Instance) void {
    instance.bus.deinit();
    instance.world.deinit();
    self.allocator.destroy(instance);
}

/// Free a `screen_layout` result.
pub fn freeScreenLayout(allocator: Allocator, laid: api.ScreenLayout) void {
    allocator.free(laid.screen);
    for (laid.widgets) |widget| {
        allocator.free(widget.kind);
        allocator.free(widget.name);
        allocator.free(widget.text);
    }
    allocator.free(laid.widgets);
    for (laid.findings) |finding| {
        allocator.free(finding.rule);
        allocator.free(finding.severity);
        allocator.free(finding.widget);
        allocator.free(finding.detail);
    }
    allocator.free(laid.findings);
}
