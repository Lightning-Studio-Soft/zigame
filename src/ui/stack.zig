//! **The shown screens** (docs/UI.md → "Screens").
//!
//! A screen is its own world: `ui/<name>.json` is an ordinary scene file, and
//! showing one loads it into a `World` of its own rather than into the game's.
//! That is the decision the whole feature rests on, and it buys three things:
//!
//!  - the game's scene file, its state digest and its saves are **unchanged**
//!    by whatever the UI is doing;
//!  - a screen is editable with everything that already exists — `load_scene
//!    ui/title.json`, the drawer, `save_scene` — because it IS a scene;
//!  - showing and hiding is cheap and total: one world in, one world out.
//!
//! The price is that a screen's reactions reach across into the game, which is
//! what `reactions.Context.game` / `.game_bus` are for: a button that adds to
//! `coins` means the GAME's variables, and the event it raises is delivered to
//! the game's rows on the game's next frame.
//!
//! Only the FRONT screen (the highest layer, then the highest `order`, latest
//! shown on a tie) takes input. Everything shown is drawn, back to front.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const reactions = @import("../components/reactions.zig");
const screen_mod = @import("../components/screen.zig");
const layout_mod = @import("layout.zig");
const save_slots = @import("save_slots.zig");
const level_select = @import("level_select.zig");
const view_mod = @import("view.zig");
const interact = @import("interact.zig");
const motions_mod = @import("motions.zig");
const names_mod = @import("names.zig");
const bindings = @import("bindings.zig");
const strings_mod = @import("strings.zig");
const words = @import("words.zig");
const data = @import("data.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const null_entity = sparse_set.null_entity;

/// The most screens up at once. A game of many windows stays far below it; it
/// is the named refusal a script that opens screens in a loop meets.
pub const max_shown: usize = 64;
/// The most that are on their way out: the oldest of more is gone at once.
const max_leaving: usize = 8;

/// Longest screen name and path an instance remembers.
pub const max_name_len: usize = screen_mod.max_name_len;
pub const max_path_len: usize = 63;

/// Why a screen that a rollback match may need again is not up (`Stack.aside`).
pub const Away = enum {
    /// It is up.
    no,
    /// The game took it down. A step back to before that brings it back.
    hidden,
    /// The person at this machine closed it, and no step back undoes that.
    closed,
    /// A scene load took it down with all the others, which its rows are not told.
    cleared,
    /// The match went back to before the game showed it. The tick that shows
    /// it, run again, brings it back.
    not_yet,
};

/// One screen that is up.
pub const Instance = struct {
    allocator: std.mem.Allocator,
    /// Its own world: the entities of `ui/<name>.json`.
    world: World,
    /// Its own event bus: a button's `click` is not the game's business until
    /// a row makes it so.
    bus: event_bus.Bus,
    name_buffer: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    path_buffer: [max_path_len + 1]u8 = @splat(0),
    path_len: u8 = 0,
    /// Which widget has the focus, or `null_entity`.
    focus: Entity = null_entity,
    /// Read off the `Screen` root when the file loaded.
    layer: screen_mod.Layer = .screen,
    order: i32 = 0,
    pauses_world: bool = true,
    captures_input: bool = true,
    interactive: screen_mod.Interactive = .none,
    /// **A menu of the person at this machine**: the pause key, a button of a
    /// screen or a tool put it up, not the game. In a network match it is no
    /// part of the match (`ops/screen_ops.zig` -> `stopsWorld`).
    own: bool = false,
    away: Away = .no,
    /// How many of a rollback match's saves have it. While one does, it is put
    /// aside when it goes, and not destroyed.
    saves: u32 = 0,
    /// What its own rows heard last (`announce`).
    told: enum { nothing, shown, hidden } = .nothing,
    /// Nothing has been focused yet, so the first layout picks a widget.
    focus_seeded: bool = false,
    /// It was up when a film began and leaves the game its input (a HUD, a bag): it
    /// goes on, and is neither drawn nor worked until the film is over
    /// (docs/STORY.md → "The picture").
    behind_film: bool = false,
    /// It has answers to a conversation on it: a click on one is an answer though the
    /// game has the input, so the pointer is to be seen (`ops/talk_ops.zig`).
    asks: bool = false,
    /// **A story put it up** (`ops/story_screen.zig`), and takes it down: who speaks, or
    /// the quests' tracker. It shows what the world holds, so it asks for none of the
    /// game's `max_shown` places and is in no save of a rollback match.
    by_itself: bool = false,
    /// What the player is doing with it: scrolled, chosen, pointed at.
    view: view_mod.View,
    /// It is what a pad types with (`ops/keyboard_ops.zig`).
    keyboard: ?Keyboard = null,
    /// How much larger than its maker drew it it is shown in the player's window
    /// (`enlarge.zig`).
    enlarged: f32 = 1,

    pub fn init(allocator: std.mem.Allocator) Instance {
        return .{
            .allocator = allocator,
            .world = World.init(allocator),
            .bus = event_bus.Bus.init(allocator),
            .view = .init(allocator),
        };
    }

    pub fn deinit(self: *Instance) void {
        self.view.deinit();
        self.bus.deinit();
        self.world.deinit();
        self.* = undefined;
    }

    pub fn name(self: *const Instance) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    pub fn path(self: *const Instance) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// How many things are on it: its widgets, and what stands in each row its
    /// lists show, which is no entity of its own.
    pub fn things(self: *const Instance) usize {
        var many = self.world.entityCount();
        const last = self.view.kept[0] orelse return many;
        for (last.nodes.items) |*node| {
            if (node.row != 0 and (node.part == .none or node.part == .cell)) many += 1;
        }
        return many;
    }

    /// Re-read the flags off the `Screen` root (called once the file is in).
    pub fn adopt(self: *Instance) void {
        const root = layout_mod.rootOf(&self.world) orelse return;
        const screen = self.world.getComponent(root, components.Screen) orelse return;
        self.layer = screen.layer;
        self.order = screen.order;
        self.pauses_world = screen.pauses_world;
        self.captures_input = screen.captures_input;
        self.interactive = screen.interactive;
        if (screen.getName().len != 0 and self.name_len == 0) self.setName(screen.getName());
        // A game's own keyboard is over everything too, has the whole pad and stops
        // nothing: that is up to the screen it types into.
        if (self.keyboard == null) return;
        self.layer = .overlay;
        self.pauses_world = false;
        self.captures_input = true;
    }

    /// Whether it is a window over the running game that can be worked now.
    fn isOpen(self: *const Instance) bool {
        return self.interactive != .none and !self.behind_film;
    }

    /// Whether it answers the pointer when that is on it.
    pub fn takesPointer(self: *const Instance) bool {
        return self.captures_input or self.isOpen();
    }

    /// Whether the keys and the pads can work it.
    pub fn takesKeys(self: *const Instance) bool {
        return self.captures_input or (self.isOpen() and self.interactive == .focus);
    }

    /// **A film has the picture**, or gives it back. What the player had open on it, or
    /// had hold of, is let go: nobody types into what is not seen.
    pub fn putBehindFilm(self: *Instance, is_behind: bool) void {
        if (is_behind and !self.behind_film) {
            const view = &self.view;
            self.stopTyping();
            view.closePopup();
            view.tips.clear(view.allocator);
            view.windows.letGo(view.allocator, false);
            view.hold = .{};
            view.touch();
        }
        self.behind_film = is_behind;
    }

    /// The keys are no field's here any more. A window that only answers the pointer
    /// has no focus to leave behind.
    pub fn stopTyping(self: *Instance) void {
        if (self.view.typing == null_entity) return;
        self.view.stopTyping();
        if (!self.takesKeys()) self.setFocus(null_entity);
    }

    /// Put the focus on a widget, or on none (`null_entity`): never in a list's
    /// row, which the walk alone does.
    pub fn setFocus(self: *Instance, entity: Entity) void {
        if (self.focus == entity) return;
        self.focus = entity;
        self.view.setFocusPlace(0, 0);
    }

    /// **The screen's file was read again** into `fresh`, which takes the world's
    /// place. What the player scrolled, chose and sorted stays with the widget of
    /// that name, and the focus where it was while something can still take it.
    pub fn replaceWorld(self: *Instance, fresh: World) void {
        var gone = self.world;
        self.world = fresh;
        self.view.follow(&gone, &self.world);
        gone.deinit();
        // An event queued for the old widgets names entities that are gone.
        self.bus.clear();
        if (self.keyboard != null) self.keyboard = .{};
        self.view.mirror = null_entity;
        // Its order, whether it pauses and whether it captures, as the file says now.
        self.adopt();
        if (takesFocus(&self.world, self.focus)) return;
        self.setFocus(null_entity);
        self.focus_seeded = false;
    }

    pub fn setName(self: *Instance, text: []const u8) void {
        const room = @min(text.len, max_name_len);
        @memcpy(self.name_buffer[0..room], text[0..room]);
        self.name_buffer[room] = 0;
        self.name_len = @intCast(room);
    }

    pub fn setPath(self: *Instance, text: []const u8) void {
        const room = @min(text.len, max_path_len);
        @memcpy(self.path_buffer[0..room], text[0..room]);
        self.path_buffer[room] = 0;
        self.path_len = @intCast(room);
    }

    fn destroy(self: *Instance) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }
};

/// What the keyboard a pad types with is made for now.
pub const Keyboard = struct {
    /// A number for the keys it has; 0 while it is as its file says.
    made_for: u64 = 0,
    /// `Shift` as the file has it, for while it is off.
    shift_look: components.Button = .{},
};

/// Whether a widget of the file is of a kind that can have the focus, whatever it
/// says now.
pub fn takesFocus(world: *const World, entity: Entity) bool {
    if (entity == null_entity or !world.isAlive(entity)) return false;
    inline for (.{ components.Button, components.List, components.TextField, components.Slider, components.Toggle, components.Tabs, components.Dropdown }) |Widget| {
        if (world.hasComponent(entity, Widget)) return true;
    }
    // A window's title does.
    if (world.getComponent(entity, components.Window)) |window| if (window.title_len != 0) return true;
    // A model that is turned by hand.
    if (world.getComponent(entity, components.ModelView)) |view| if (view.turnable) return true;
    // Its links do.
    return if (world.getComponent(entity, components.Text)) |text| text.rich else false;
}

/// What the host lends every screen's rows: the same hooks the game's own
/// reactions get, so a Button's `play_sound` and `rumble` rows do what they
/// do on a game entity (docs/UI.md -> "The events, and the reaction rows").
pub const Hooks = struct {
    sound: ?reactions.Sound = null,
    rumble: ?reactions.RumbleHook = null,
    pad_light: ?reactions.RumbleHook = null,
    cue: ?reactions.CueHook = null,
    /// The tables the lists show, for a row that says `{item.id}`.
    tables: ?*const data.Store = null,
    /// Told of everything that happens on a screen, before its rows run.
    told: ?Told = null,
    /// Types what a `type_text` or a `type_key` row says.
    typist: ?reactions.TypeHook = null,
    /// Asks what an `ask` row says.
    asker: ?reactions.AskHook = null,
    /// The game a slider or a tick box of the screen may be bound to, for a row that
    /// says `{Volume.value}`.
    sources: bindings.Sources = .{},
    /// The game is a match's that has to be the same on every machine
    /// (`reactions.Context.match_told`).
    match_told: ?*bool = null,
};

/// Whoever listens to the screens: the scripts (`zigame.on("ui_click", …)`).
pub const Told = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, instance: *Instance, event: *const event_bus.Event) void,
};

/// What one screen's frame did, handed back to the host to perform.
pub const Outcome = struct {
    /// Set by the host before the screens run; read by `run`.
    hooks: Hooks = .{},
    /// Screen changes a row asked for.
    screens: [reactions.max_screen_requests]reactions.ScreenRequest = @splat(.{}),
    screen_count: u8 = 0,
    /// A `quit_game` row ran.
    quit: bool = false,
    /// The `load_scene` rows that ran, in order (each with its mode).
    scenes: [reactions.max_scene_requests]reactions.SceneRequest = @splat(.{}),
    scene_count: u8 = 0,
    /// A `save_game` / `load_game` row ran.
    save_slot: [reactions.max_slot_len + 1]u8 = @splat(0),
    save_slot_len: u8 = 0,
    save_is_load: bool = false,
    /// A slot picker's Delete was confirmed (`save_slots.react`).
    delete_slot: [save_slots.max_slot_len + 1]u8 = @splat(0),
    delete_slot_len: u8 = 0,
    /// The `start_level` / `complete_level` / `leave_level` rows that ran (a
    /// level select's pick too), in order.
    levels: [reactions.max_level_requests]reactions.LevelRequest = @splat(.{}),
    level_count: u8 = 0,
    /// A `host_game` / `join_game` / `leave_game` row ran.
    net: reactions.NetRequest = .{},

    pub fn requestedScreens(self: *const Outcome) []const reactions.ScreenRequest {
        return self.screens[0..@min(self.screen_count, reactions.max_screen_requests)];
    }

    /// The path of the last scene change a row asked for, or null.
    pub fn requestedScene(self: *const Outcome) ?[]const u8 {
        if (self.scene_count == 0) return null;
        return self.scenes[self.scene_count - 1].getPath();
    }

    /// Every scene change the rows asked for, in order.
    pub fn requestedScenes(self: *const Outcome) []const reactions.SceneRequest {
        return self.scenes[0..@min(self.scene_count, reactions.max_scene_requests)];
    }

    pub fn requestedSave(self: *const Outcome) ?reactions.SaveRequest {
        if (self.save_slot_len == 0) return null;
        return .{ .slot = self.save_slot[0..self.save_slot_len], .load = self.save_is_load };
    }

    /// The save a slot picker's confirmed Delete asked to throw away, or null.
    pub fn requestedDelete(self: *const Outcome) ?[]const u8 {
        if (self.delete_slot_len == 0) return null;
        return self.delete_slot[0..self.delete_slot_len];
    }

    /// Every level change the rows asked for, in order.
    pub fn requestedLevels(self: *const Outcome) []const reactions.LevelRequest {
        return self.levels[0..@min(self.level_count, reactions.max_level_requests)];
    }

    /// A multiplayer session request raised by a button row, or null.
    pub fn requestedNet(self: *const Outcome) ?reactions.NetRequest {
        if (self.net.verb == .none) return null;
        return self.net;
    }

    /// Fold in what a slot picker asked for this frame.
    pub fn absorbPicked(self: *Outcome, picked: *const save_slots.Picked) void {
        const slot = picked.requestedDelete() orelse return;
        @memcpy(self.delete_slot[0..slot.len], slot);
        self.delete_slot_len = @intCast(slot.len);
    }

    /// Fold what one screen's reaction context asked for into the run's total.
    pub fn absorb(self: *Outcome, ctx: *const reactions.Context) void {
        for (ctx.requestedScreens()) |request| {
            if (self.screen_count >= reactions.max_screen_requests) break;
            self.screens[self.screen_count] = request;
            self.screen_count += 1;
        }
        if (ctx.quit_requested) self.quit = true;
        for (ctx.requestedScenes()) |request| {
            if (self.scene_count >= reactions.max_scene_requests) break;
            self.scenes[self.scene_count] = request;
            self.scene_count += 1;
        }
        if (ctx.requestedSave()) |save| {
            @memcpy(self.save_slot[0..save.slot.len], save.slot);
            self.save_slot_len = @intCast(save.slot.len);
            self.save_is_load = save.load;
        }
        for (ctx.requestedLevels()) |request| {
            if (self.level_count >= reactions.max_level_requests) break;
            self.levels[self.level_count] = request;
            self.level_count += 1;
        }
        if (ctx.requestedNet()) |net_req| self.net = net_req;
    }
};

/// **The screens a save of a rollback match has**, back to front. They are kept
/// and not copied: what a person does on one is theirs, and stays.
pub const Moment = struct {
    up: []Kept = &.{},

    const Kept = struct { instance: *Instance, own: bool };

    fn has(self: *const Moment, instance: *const Instance) bool {
        for (self.up) |*one| if (one.instance == instance) return true;
        return false;
    }
};

/// The screens that are up, back to front.
pub const Stack = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(*Instance) = .empty,
    /// Those that were taken down and say how they go, in draw order: they are painted
    /// until they have, and are nothing else any more.
    leaving: std.ArrayList(*Instance) = .empty,
    /// The window a person pressed or went to last: it has the keys as long as it is up and
    /// takes them, whatever else came up below it.
    worked: ?*Instance = null,
    /// While a chunk of the agent's Lua is on trial (`beginTrial`).
    trial: ?Trial = null,
    /// **Neither up nor on its way out, and not gone**, in a rollback match: what a save
    /// still has, or what a tick that runs again may show again. Nobody finds, draws or
    /// asks these. Empty in every other game.
    aside: std.ArrayList(*Instance) = .empty,

    pub fn init(allocator: std.mem.Allocator) Stack {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Stack) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.leaving.deinit(self.allocator);
        for (self.aside.items) |instance| instance.destroy();
        self.aside.deinit(self.allocator);
    }

    pub fn shown(self: *const Stack) []const *Instance {
        return self.entries.items;
    }

    /// Take every screen down (Stop, a scene load, closing the project).
    pub fn clear(self: *Stack) void {
        self.keepTrial();
        for (self.entries.items) |instance| {
            instance.away = .cleared;
            self.finish(instance);
        }
        self.entries.clearRetainingCapacity();
        for (self.leaving.items) |instance| self.finish(instance);
        self.leaving.clearRetainingCapacity();
        self.worked = null;
    }

    /// It is neither up nor on its way out any more: gone, or aside while a save has it.
    fn finish(self: *Stack, instance: *Instance) void {
        if (instance.saves == 0) return instance.destroy();
        // `save` and `goBack` made room for whatever a save has.
        self.aside.appendAssumeCapacity(instance);
    }

    pub fn find(self: *const Stack, name: []const u8) ?*Instance {
        for (self.entries.items) |instance| {
            if (std.mem.eql(u8, instance.name(), name)) return instance;
        }
        return null;
    }

    pub fn isShown(self: *const Stack, name: []const u8) bool {
        return self.find(name) != null;
    }

    pub const Error = error{ OutOfMemory, TooManyScreens };

    /// Make room for a screen and hand back its empty world for the caller to
    /// load the file into. The caller calls `adopt`/`sort` afterwards, or
    /// `remove` when the file would not load.
    pub fn push(self: *Stack, name: []const u8, path: []const u8) Error!*Instance {
        if (self.isFull()) return error.TooManyScreens;
        const instance = try self.add(name, path);
        // What has just come up is what a person looks at now.
        self.worked = null;
        return instance;
    }

    /// One a story puts up by itself. There is always a place for it, and the window a
    /// person works in keeps the keys.
    pub fn pushByItself(self: *Stack, name: []const u8, path: []const u8) error{OutOfMemory}!*Instance {
        const instance = try self.add(name, path);
        instance.by_itself = true;
        return instance;
    }

    /// Whether the game has as many up as it may.
    fn isFull(self: *const Stack) bool {
        var many: usize = 0;
        for (self.entries.items) |instance| many += @intFromBool(!instance.by_itself);
        return many >= max_shown;
    }

    fn add(self: *Stack, name: []const u8, path: []const u8) error{OutOfMemory}!*Instance {
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const instance = try self.allocator.create(Instance);
        instance.* = .init(self.allocator);
        instance.setName(name);
        instance.setPath(path);
        self.entries.appendAssumeCapacity(instance);
        return instance;
    }

    /// The file of one that came up is read. Was the screen of that name still on its way
    /// out, then it comes back from there, and the old one is gone. One that a trial or a
    /// save has stays as it is, and what comes back goes on from a copy.
    pub fn comeBack(self: *Stack, instance: *Instance) void {
        const index = for (self.leaving.items, 0..) |old, index| {
            if (std.mem.eql(u8, old.name(), instance.name())) break index;
        } else return;
        const old = self.leaving.items[index];
        const is_set_aside = self.isSetAside(old);
        defer if (!is_set_aside) self.finish(old);
        if (is_set_aside or old.saves != 0) {
            // Without the memory for it, it comes back when the chunk stands (`keepTrial`).
            const same = old.view.motions.copy(self.allocator) catch return;
            instance.view.motions.deinit(self.allocator);
            instance.view.motions = same;
        } else std.mem.swap(motions_mod.Motions, &instance.view.motions, &old.view.motions);
        _ = self.leaving.orderedRemove(index);
        instance.view.motions.comeBack(self.allocator, &old.world, &instance.world);
    }

    /// The game has stopped, and no frame comes that would take what moves on: one that was
    /// going is gone, and what was coming is there.
    pub fn settle(self: *Stack) void {
        self.keepTrial();
        for (self.leaving.items) |instance| self.finish(instance);
        self.leaving.clearRetainingCapacity();
        for (self.entries.items) |instance| {
            if (instance.view.motions.isEmpty()) continue;
            instance.view.motions.forget();
            instance.view.touch();
        }
    }

    /// Take one down. False when it was not up.
    pub fn remove(self: *Stack, name: []const u8) bool {
        return self.takeDown(name, .hidden);
    }

    /// `remove`, and why: a rollback match brings back what the game took down.
    pub fn takeDown(self: *Stack, name: []const u8, why: Away) bool {
        for (self.entries.items, 0..) |instance, index| {
            if (!std.mem.eql(u8, instance.name(), name)) continue;
            _ = self.entries.orderedRemove(index);
            if (self.worked == instance) self.worked = null;
            if (!self.isSetAside(instance)) self.letGo(instance, why);
            return true;
        }
        return false;
    }

    /// One that says how it goes is painted until it has (`motions.zig`), if it has had a
    /// frame at all. What was open on it goes at once, and it is told no more of what is in
    /// a hand.
    fn letGo(self: *Stack, instance: *Instance, why: Away) void {
        instance.away = why;
        const view = &instance.view;
        if (view.motions.clock == 0 or !view.motions.leaveAll(&instance.world)) return self.finish(instance);
        instance.stopTyping();
        view.closePopup();
        view.tips.clear(view.allocator);
        view.setCarried(null, .{});
        if (self.leaving.items.len >= max_leaving) {
            const oldest = self.leaving.orderedRemove(0);
            if (!self.isSetAside(oldest)) self.finish(oldest);
        }
        self.leaving.append(self.allocator, instance) catch return self.finish(instance);
        std.mem.sort(*Instance, self.leaving.items, {}, lessThan);
    }

    // ─── A step back in a rollback match ─────────────────────────────────────

    /// What is up now, for `goBack`. `forget` lets go of it.
    pub fn save(self: *Stack) error{OutOfMemory}!Moment {
        var many: usize = 0;
        for (self.entries.items) |instance| many += @intFromBool(!instance.by_itself);
        const up = try self.allocator.alloc(Moment.Kept, many);
        errdefer self.allocator.free(up);
        try self.makeRoom();
        var filled: usize = 0;
        for (self.entries.items) |instance| {
            if (instance.by_itself) continue;
            up[filled] = .{ .instance = instance, .own = instance.own };
            filled += 1;
            instance.saves += 1;
        }
        return .{ .up = up };
    }

    /// Room for every screen there is, up or aside.
    fn makeRoom(self: *Stack) error{OutOfMemory}!void {
        const all = self.entries.items.len + self.leaving.items.len + self.aside.items.len;
        try self.aside.ensureTotalCapacity(self.allocator, all);
        try self.entries.ensureTotalCapacity(self.allocator, all);
    }

    pub fn forget(self: *Stack, moment: *const Moment) void {
        for (moment.up) |one| {
            one.instance.saves -= 1;
            if (one.instance.saves != 0) continue;
            // Up or on its way out, it goes when it goes.
            const index = std.mem.indexOfScalar(*Instance, self.aside.items, one.instance) orelse continue;
            self.aside.orderedRemove(index).destroy();
        }
        self.allocator.free(moment.up);
    }

    /// **As it was at `moment`**: what the game took down since is up again, and
    /// what it has shown since is not up yet (`again`). A menu the person at
    /// this machine has opened since stays, for no tick will open it again.
    pub fn goBack(self: *Stack, moment: *const Moment) error{OutOfMemory}!void {
        try self.makeRoom();
        const were_up = try self.allocator.dupe(*Instance, self.entries.items);
        defer self.allocator.free(were_up);
        self.entries.clearRetainingCapacity();
        for (moment.up) |one| {
            if (one.instance.away == .closed) continue;
            // It was put aside by a step back, and is up after all.
            if (one.instance.away == .not_yet) one.instance.saves -= 1;
            self.takeUp(one.instance);
            one.instance.own = one.own;
        }
        for (were_up) |instance| {
            if (moment.has(instance)) continue;
            // A story's goes by what the world says once the ticks have run again.
            if (instance.by_itself) {
                self.entries.appendAssumeCapacity(instance);
            } else if (!instance.own) {
                instance.saves += 1;
                instance.away = .not_yet;
                self.aside.appendAssumeCapacity(instance);
            } else if (self.isFull() or self.isShown(instance.name())) {
                self.letGo(instance, .closed);
            } else self.entries.appendAssumeCapacity(instance);
        }
        if (self.worked) |window_one| {
            if (std.mem.indexOfScalar(*Instance, self.entries.items, window_one) == null) self.worked = null;
        }
        self.sort();
    }

    /// Up again, from wherever it is: one on its way out comes back from there. There is
    /// room for it.
    fn takeUp(self: *Stack, instance: *Instance) void {
        for ([_]*std.ArrayList(*Instance){ &self.aside, &self.leaving }) |list| {
            if (std.mem.indexOfScalar(*Instance, list.items, instance)) |index| _ = list.orderedRemove(index);
        }
        if (instance.view.motions.is_leaving) {
            instance.view.motions.stayAll(&instance.world);
            instance.view.touch();
        }
        instance.away = .no;
        self.entries.appendAssumeCapacity(instance);
    }

    /// **The game shows a screen in a tick that runs again**: the one it showed
    /// the first time, with the person's focus on it and its rows' music
    /// playing. Null when it is another file's, or shown for the first time.
    /// The caller sorts.
    pub fn again(self: *Stack, name: []const u8, path: []const u8) ?*Instance {
        if (self.isFull()) return null;
        const kept = path[0..@min(path.len, max_path_len)];
        for (self.aside.items) |instance| {
            if (instance.away != .not_yet or !std.mem.eql(u8, instance.name(), name) or !std.mem.eql(u8, instance.path(), kept)) continue;
            self.entries.ensureUnusedCapacity(self.allocator, 1) catch return null;
            instance.saves -= 1;
            self.takeUp(instance);
            instance.own = false;
            return instance;
        }
        return null;
    }

    /// The ticks have run again, and none of them showed `instance` (`.not_yet`): it goes
    /// as any other that is taken down.
    pub fn neverShown(self: *Stack, instance: *Instance) void {
        instance.saves -= 1;
        _ = self.aside.orderedRemove(std.mem.indexOfScalar(*Instance, self.aside.items, instance).?);
        self.letGo(instance, .hidden);
    }

    // ─── A chunk of the agent's Lua, on trial ────────────────────────────────

    /// The screens there were as it began.
    const Trial = struct {
        /// Those that were up, then those on their way out, each in draw order.
        were: []*Instance,
        up: usize,
        worked: ?*Instance,

        fn had(self: *const Trial, instance: *Instance) bool {
            return std.mem.indexOfScalar(*Instance, self.were, instance) != null;
        }
    };

    /// **From now on what takes a screen down leaves it as it is**, neither changed nor
    /// destroyed, until `undoTrial` or `keepTrial`: a chunk that fails changes nothing
    /// (`ops/lua_take_back.zig`), and what the player has typed, scrolled and opened is no
    /// part of any file. No frame passes in between.
    pub fn beginTrial(self: *Stack) error{OutOfMemory}!void {
        self.keepTrial();
        const up = self.entries.items.len;
        const were = try self.allocator.alloc(*Instance, up + self.leaving.items.len);
        @memcpy(were[0..up], self.entries.items);
        @memcpy(were[up..], self.leaving.items);
        self.trial = .{ .were = were, .up = up, .worked = self.worked };
    }

    /// What the chunk did stands: the screens it took down go now, each in its own way, and
    /// one it showed again comes back from there. Nothing without a trial.
    pub fn keepTrial(self: *Stack) void {
        const trial = self.trial orelse return;
        self.trial = null;
        defer self.allocator.free(trial.were);
        // Those that were going first: one more that goes may be one too many for them.
        for (trial.were[trial.up..]) |instance| if (!self.holds(instance)) self.finish(instance);
        for (trial.were[0..trial.up]) |instance| if (!self.holds(instance)) self.letGo(instance, .hidden);
        for (self.entries.items) |instance| if (!trial.had(instance)) self.comeBack(instance);
    }

    /// The screens are the ones there were, in their order. What was written on them is the
    /// caller's to put back.
    pub fn undoTrial(self: *Stack) void {
        const trial = self.trial orelse return;
        self.trial = null;
        defer self.allocator.free(trial.were);
        for ([_]*std.ArrayList(*Instance){ &self.entries, &self.leaving }) |list| {
            for (list.items) |instance| if (!trial.had(instance)) instance.destroy();
            list.clearRetainingCapacity();
        }
        // They were in these lists before, so there is room for them.
        self.entries.appendSliceAssumeCapacity(trial.were[0..trial.up]);
        self.leaving.appendSliceAssumeCapacity(trial.were[trial.up..]);
        self.worked = trial.worked;
    }

    /// Whether a trial keeps it, whatever is done to it.
    fn isSetAside(self: *const Stack, instance: *Instance) bool {
        return if (self.trial) |*trial| trial.had(instance) else false;
    }

    fn holds(self: *const Stack, instance: *Instance) bool {
        for ([_][]const *Instance{ self.entries.items, self.leaving.items }) |list| {
            if (std.mem.indexOfScalar(*Instance, list, instance) != null) return true;
        }
        return false;
    }

    /// One frame of those that go, the last of some.
    pub fn stepLeaving(self: *Stack) void {
        var index = self.leaving.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.leaving.items[index];
            if (instance.view.motions.step(&instance.world)) instance.view.touch();
            if (instance.view.motions.isGone(&instance.world)) self.finish(self.leaving.orderedRemove(index));
        }
    }

    /// Whether one that goes is painted under a screen that is up: on a tie it is.
    pub fn isUnder(going: *Instance, shown_one: *Instance) bool {
        return !lessThan({}, shown_one, going);
    }

    /// Put them in draw order: by layer, by `order` within one, and by the
    /// order they were shown on a tie (a stable sort, so a pause menu opened
    /// over a HUD stays over it).
    pub fn sort(self: *Stack) void {
        std.mem.sort(*Instance, self.entries.items, {}, lessThan);
    }

    /// Bring one over the others of its layer and `order` (a window that was
    /// clicked), never over a higher layer.
    pub fn raise(self: *Stack, instance: *Instance) void {
        const index = std.mem.indexOfScalar(*Instance, self.entries.items, instance) orelse return;
        self.entries.appendAssumeCapacity(self.entries.orderedRemove(index));
        self.sort();
        self.worked = instance;
    }

    /// Whether the keys may go on to another window: two at least that take them, and no
    /// menu that has them.
    pub fn canTurn(self: *const Stack) bool {
        return !self.capturesInput() and self.other() != null;
    }

    /// The next window has the keys, over the others of its layer. False when there is none.
    pub fn turn(self: *Stack) bool {
        if (self.capturesInput()) return false;
        self.raise(self.other() orelse return false);
        return true;
    }

    /// The lowest window that takes the keys and does not have them: gone to again and
    /// again, each has its turn.
    fn other(self: *const Stack) ?*Instance {
        const now = self.keys();
        for (self.entries.items) |instance| if (instance != now and instance.takesKeys()) return instance;
        return null;
    }

    /// The screen input goes to: the last one in draw order that captures it.
    /// Null when nothing shown wants input, which is when the game keeps it.
    pub fn front(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            if (self.entries.items[index].captures_input) return self.entries.items[index];
        }
        return null;
    }

    /// The keyboard a pad types with, while it is up.
    pub fn keyboard(self: *const Stack) ?*Instance {
        for (self.entries.items) |instance| if (instance.keyboard != null) return instance;
        return null;
    }

    /// **The screen somebody types in**, unless a menu has come up over it. (The
    /// keyboard of a pad types into another one.)
    pub fn typingIn(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.entries.items[index];
            if (instance.keyboard != null) continue;
            if (instance.view.typing != null_entity) return instance;
            if (instance.captures_input) return null;
        }
        return null;
    }

    /// The screen with a list open over it (a drop-down's), unless a menu has come up
    /// over that.
    pub fn popupIn(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.entries.items[index];
            if (instance.view.popup != null) return instance;
            if (instance.captures_input) return null;
        }
        return null;
    }

    /// The topmost screen with a tooltip pinned over it, unless a menu has come up over
    /// that.
    pub fn pinnedIn(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.entries.items[index];
            if (instance.view.tips.pinned.items.len != 0) return instance;
            if (instance.captures_input) return null;
        }
        return null;
    }

    /// **The screen the keys and the pads work**: the one with a list open, the keyboard
    /// on the screen, the one that is typed in, else the topmost that takes them. A menu,
    /// or a window over the running game that wants the focus.
    pub fn keys(self: *const Stack) ?*Instance {
        if (self.popupIn()) |instance| return instance;
        if (self.keyboard()) |instance| return instance;
        if (self.typingIn()) |instance| return instance;
        const has_menu = self.capturesInput();
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.entries.items[index];
            if (!instance.takesKeys()) continue;
            // The window a person went to or pressed last, on whatever layer it is.
            if (!has_menu) if (self.worked) |worked| if (worked.takesKeys()) return worked;
            return instance;
        }
        return null;
    }

    /// Whether anything up answers while the game keeps its input.
    pub fn isInteractive(self: *const Stack) bool {
        for (self.entries.items) |instance| {
            if (instance.isOpen()) return true;
        }
        return false;
    }

    /// The topmost window a player opened over the running game: what Escape
    /// closes. A chat or an action bar that stays is on the `hud` layer.
    pub fn window(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const instance = self.entries.items[index];
            if (instance.layer == .window and instance.isOpen() and !instance.captures_input) return instance;
        }
        return null;
    }

    /// Whether something up is there to be pointed at, so that a game that hides
    /// or locks the cursor gives it back meanwhile. A bar on the `hud` layer is
    /// not: it is used with whatever cursor the game shows.
    pub fn wantsCursor(self: *const Stack) bool {
        for (self.entries.items) |instance| {
            if (instance.captures_input or instance.asks) return true;
            if (instance.isOpen() and instance.layer != .hud) return true;
        }
        return false;
    }

    /// The one drawn over all the others, whether or not it takes input.
    pub fn top(self: *const Stack) ?*Instance {
        const count = self.entries.items.len;
        return if (count == 0) null else self.entries.items[count - 1];
    }

    /// The one over all the others but for a story's, which the game does not take down.
    pub fn topOfGame(self: *const Stack) ?*Instance {
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            if (!self.entries.items[index].by_itself) return self.entries.items[index];
        }
        return null;
    }

    /// The names of the game's own that are up, back to front, for what starts with them.
    pub fn namesOfGame(self: *const Stack, names: [][]const u8) void {
        var count: usize = 0;
        for (self.entries.items) |instance| {
            if (instance.by_itself or count == names.len) continue;
            names[count] = instance.name();
            count += 1;
        }
    }

    /// Whether anything up freezes the game.
    pub fn pausesWorld(self: *const Stack) bool {
        for (self.entries.items) |instance| {
            if (instance.pauses_world) return true;
        }
        return false;
    }

    /// Whether anything up takes the game's own actions away.
    pub fn capturesInput(self: *const Stack) bool {
        for (self.entries.items) |instance| {
            if (instance.captures_input) return true;
        }
        return false;
    }
};

fn lessThan(_: void, left: *Instance, right: *Instance) bool {
    if (left.layer != right.layer) return @backingInt(left.layer) < @backingInt(right.layer);
    return left.order < right.order;
}

// ─── What a frame of one screen does ───────────────────────────────────────

/// What one screen's frame reads of the keys, the pads and the pointer.
pub const Input = interact.Input;

/// Bring in what the LAST drain emitted (a `screen_shown`, a row that emitted
/// an event) before anything of this frame's is added.
///
/// ⚠ It is its own call rather than the first line of `run` for a reason worth
/// writing down: `Bus.beginFrame` **clears** the queue before swapping the next
/// frame's in, so a `click` emitted and then followed by `beginFrame` is thrown
/// away — the button pressed, and nothing happened. The order is always begin,
/// emit, drain.
pub fn beginFrame(instance: *Instance) void {
    instance.bus.beginFrame();
}

/// Move the focus, scroll, press what is pressed (`interact.zig`), and run
/// whatever that raised.
///
/// `nodes` is this screen laid out for the window it is being shown in — the
/// same list the painter draws, so what a person clicks and what they see can
/// never disagree.
pub fn handleInput(
    instance: *Instance,
    nodes: []const layout_mod.Node,
    input: Input,
    registry: *const ComponentRegistry,
    game: *World,
    game_bus: *event_bus.Bus,
    outcome: *Outcome,
) void {
    interact.apply(instance, nodes, input);
    drain(instance, registry, game, game_bus, outcome, input.back);
}

/// One frame of a screen that is NOT the front one: no input, but its rows
/// still run (a `screen_shown` row starting the music, an event a row emitted
/// last frame).
pub fn runFrame(
    instance: *Instance,
    registry: *const ComponentRegistry,
    game: *World,
    game_bus: *event_bus.Bus,
    outcome: *Outcome,
) void {
    beginFrame(instance);
    run(instance, registry, game, game_bus, outcome);
}

/// Drain this screen's bus: its rows run against ITS world, with the game's
/// world and bus behind them (docs/UI.md → "Bindings").
pub fn run(
    instance: *Instance,
    registry: *const ComponentRegistry,
    game: *World,
    game_bus: *event_bus.Bus,
    outcome: *Outcome,
) void {
    drain(instance, registry, game, game_bus, outcome, false);
}

/// `run`, with this frame's `ui_back` for a slot picker's question. The rows
/// run first; then the picker reads the same drained queue (`save_slots.react`)
/// and turns presses on its rows into a load (through the same context, so
/// the host performs it like a `load_game` row's) or a delete.
fn drain(
    instance: *Instance,
    registry: *const ComponentRegistry,
    game: *World,
    game_bus: *event_bus.Bus,
    outcome: *Outcome,
    back: bool,
) void {
    var about = About{ .instance = instance, .hooks = &outcome.hooks };
    var ctx = reactions.Context{
        .world = &instance.world,
        .registry = registry,
        .bus = &instance.bus,
        .game = game,
        .game_bus = game_bus,
        .own_screen = instance.name(),
        .match_told = outcome.hooks.match_told,
        .sound = outcome.hooks.sound,
        .rumble = outcome.hooks.rumble,
        .pad_light = outcome.hooks.pad_light,
        .cue = outcome.hooks.cue,
        .typist = outcome.hooks.typist,
        .asker = outcome.hooks.asker,
        .watch = if (outcome.hooks.told != null) .{ .ctx = &about, .call = About.tell } else null,
        .fill = if (outcome.hooks.tables != null) .{ .ctx = &about, .call = About.fill, .say = About.say } else null,
    };
    reactions.run(&ctx);
    const picked = save_slots.react(&ctx, instance.bus.queue.items, back);
    outcome.absorbPicked(&picked);
    // A level select's pick: a level start, through the same context.
    level_select.react(&ctx, instance.bus.queue.items);
    outcome.absorb(&ctx);
    // Its rows and the scripts have read what was submitted.
    instance.view.clearSubmitted();
}

/// What an event of this screen is about, for its rows and for the scripts.
const About = struct {
    instance: *Instance,
    hooks: *const Hooks,

    fn tell(ctx: *anyopaque, event: *const event_bus.Event) void {
        const self: *About = @ptrCast(@alignCast(ctx));
        const told = self.hooks.told orelse return;
        told.call(told.ctx, self.instance, event);
    }

    /// `{item.id}`, `{index}` and what the screen's own lists say. Any other name of a
    /// line that is read again where it goes stays as it is written: `{coins}` set into
    /// a label is that label's line. A line that is used up here has all of its values.
    fn fill(ctx: *anyopaque, event: *const event_bus.Event, line: []const u8, is_line: bool, buffer: []u8) []const u8 {
        const self: *About = @ptrCast(@alignCast(ctx));
        const own = names_mod.Own{ .world = &self.instance.world, .view = &self.instance.view, .tables = self.hooks.tables.? };
        var names = names_mod.Names{ .sources = self.hooks.sources, .own = own };
        var scope = words.Scope{
            .outside = if (is_line) names.ownOnly() else names.outside(),
            .strings = self.hooks.sources.strings,
            .link = if (event.kind == .link) self.instance.view.followed.items else null,
            .menu = if (event.kind == .menu) self.instance.view.followed.items else null,
        };
        if (names_mod.rowOf(own, event.source, event.row)) |row| {
            scope.row = &row.set.rows.items[row.index];
            const held = self.instance.view.lists.get(row.list);
            scope.index = if (held) |list| list.positionOf(row.set, event.row) orelse row.index else row.index;
        }
        return words.fill(buffer, line, &scope, is_line);
    }

    /// **What a row says to the player.** The line a `@key` stands for has the row's values
    /// in it like any other. A label is told the key itself, and says it in whatever
    /// language there is then, unless that line names something nobody knows afterwards.
    fn say(ctx: *anyopaque, event: *const event_bus.Event, line: []const u8, is_line: bool, buffer: []u8) []const u8 {
        const self: *About = @ptrCast(@alignCast(ctx));
        const strings = self.hooks.sources.strings;
        if (!strings_mod.isKey(line)) return fill(ctx, event, if (is_line) line else strings_mod.spoken(strings, line), is_line, buffer);
        // The row of a table may say which key: `@{item.asks}`.
        var key: [reactions.max_value_len]u8 = undefined;
        const found = strings_mod.spoken(strings, fill(ctx, event, line, false, &key));
        const said = fill(ctx, event, found, is_line, buffer);
        if (is_line and std.mem.startsWith(u8, found, said)) return fill(ctx, event, line, true, buffer);
        return said;
    }
};

/// Say a screen came up, so a `screen_shown` row can start the music. It is
/// queued for the NEXT frame because a screen is shown between frames (from an
/// op, or from a row that ran during the last drain), and this frame's queue is
/// about to be cleared by `beginFrame`.
pub fn announce(instance: *Instance, event_name: []const u8) void {
    instance.told = if (std.mem.eql(u8, event_name, screen_mod.hidden_event)) .hidden else .shown;
    const root = layout_mod.rootOf(&instance.world) orelse return;
    var event = event_bus.Event{ .kind = .custom, .source = root };
    event.setName(event_name);
    instance.bus.emitNextFrame(event);
}

test {
    _ = @import("stack_tests.zig");
}
