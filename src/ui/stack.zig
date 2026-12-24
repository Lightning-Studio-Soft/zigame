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
//! Only the FRONT screen (the highest `order`, latest shown on a tie) takes
//! input. Everything shown is drawn, in `order`.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const reactions = @import("../components/reactions.zig");
const screen_mod = @import("../components/screen.zig");
const layout_mod = @import("layout.zig");
const navigation = @import("navigation.zig");
const save_slots = @import("save_slots.zig");
const level_select = @import("level_select.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const null_entity = sparse_set.null_entity;

/// How many screens may be up at once. Four is a HUD, a menu over it, a dialog
/// over that and one to spare; a fifth is a design that wants a scene.
pub const max_shown: usize = 4;

/// Longest screen name and path an instance remembers.
pub const max_name_len: usize = screen_mod.max_name_len;
pub const max_path_len: usize = 63;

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
    order: i32 = 0,
    pauses_world: bool = true,
    captures_input: bool = true,
    /// **A menu of the person at this machine**: the pause key, a button of a
    /// screen or a tool put it up, not the game. In a network match it is no
    /// part of the match (`ops/screen_ops.zig` -> `stopsWorld`).
    own: bool = false,
    /// Nothing has been focused yet, so the first layout picks a widget.
    focus_seeded: bool = false,
    /// How much larger it is shown than its maker drew it (`enlarge.zig`), and
    /// for which window and wish that was found.
    enlarged: f32 = 1,
    enlarged_for: ?struct { width: u32, height: u32, wanted: f32 } = null,

    pub fn name(self: *const Instance) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    pub fn path(self: *const Instance) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// Re-read the flags off the `Screen` root (called once the file is in).
    pub fn adopt(self: *Instance) void {
        const root = layout_mod.rootOf(&self.world) orelse return;
        const screen = self.world.getComponent(root, components.Screen) orelse return;
        self.order = screen.order;
        self.pauses_world = screen.pauses_world;
        self.captures_input = screen.captures_input;
        if (screen.getName().len != 0 and self.name_len == 0) self.setName(screen.getName());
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
        self.bus.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }
};

/// What the host lends every screen's rows: the same hooks the game's own
/// reactions get, so a Button's `play_sound` and `rumble` rows do what they
/// do on a game entity (docs/UI.md -> "The events, and the reaction rows").
pub const Hooks = struct {
    sound: ?reactions.Sound = null,
    rumble: ?reactions.RumbleHook = null,
    pad_light: ?reactions.RumbleHook = null,
    cue: ?reactions.CueHook = null,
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

/// The screens that are up, in draw order.
pub const Stack = struct {
    allocator: std.mem.Allocator,
    entries: [max_shown]*Instance = undefined,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Stack {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Stack) void {
        self.clear();
    }

    pub fn shown(self: *const Stack) []const *Instance {
        return self.entries[0..self.count];
    }

    /// Take every screen down (Stop, a scene load, closing the project).
    pub fn clear(self: *Stack) void {
        for (self.entries[0..self.count]) |instance| instance.destroy();
        self.count = 0;
    }

    pub fn find(self: *const Stack, name: []const u8) ?*Instance {
        for (self.entries[0..self.count]) |instance| {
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
        if (self.count >= max_shown) return error.TooManyScreens;
        const instance = try self.allocator.create(Instance);
        instance.* = .{
            .allocator = self.allocator,
            .world = World.init(self.allocator),
            .bus = event_bus.Bus.init(self.allocator),
        };
        instance.setName(name);
        instance.setPath(path);
        self.entries[self.count] = instance;
        self.count += 1;
        return instance;
    }

    /// Take one down. False when it was not up.
    pub fn remove(self: *Stack, name: []const u8) bool {
        for (self.entries[0..self.count], 0..) |instance, index| {
            if (!std.mem.eql(u8, instance.name(), name)) continue;
            instance.destroy();
            var shift = index;
            while (shift + 1 < self.count) : (shift += 1) self.entries[shift] = self.entries[shift + 1];
            self.count -= 1;
            return true;
        }
        return false;
    }

    /// Put them in draw order: by `order`, and by the order they were shown on
    /// a tie (a stable sort, so a pause menu opened over a HUD stays over it).
    pub fn sort(self: *Stack) void {
        std.mem.sort(*Instance, self.entries[0..self.count], {}, lessThan);
    }

    /// The screen input goes to: the last one in draw order that captures it.
    /// Null when nothing shown wants input, which is when the game keeps it.
    pub fn front(self: *const Stack) ?*Instance {
        var index = self.count;
        while (index > 0) {
            index -= 1;
            if (self.entries[index].captures_input) return self.entries[index];
        }
        return null;
    }

    /// Whether anything up freezes the game.
    pub fn pausesWorld(self: *const Stack) bool {
        for (self.entries[0..self.count]) |instance| {
            if (instance.pauses_world) return true;
        }
        return false;
    }

    /// Whether anything up takes the game's own actions away.
    pub fn capturesInput(self: *const Stack) bool {
        for (self.entries[0..self.count]) |instance| {
            if (instance.captures_input) return true;
        }
        return false;
    }
};

fn lessThan(_: void, left: *Instance, right: *Instance) bool {
    return left.order < right.order;
}

// ─── What a frame of one screen does ───────────────────────────────────────

/// The input one screen's frame reads. Everything is "this frame": a press,
/// not a hold, because a menu that scrolls at 60 items a second is unusable.
pub const Input = struct {
    up: bool = false,
    down: bool = false,
    left: bool = false,
    right: bool = false,
    accept: bool = false,
    back: bool = false,
    /// Where the pointer is, in the window's pixels, or null.
    pointer: ?[2]f32 = null,
    /// The pointer MOVED since the last frame (or has just appeared). Only a
    /// moving pointer takes the focus: one resting over a button must not pin
    /// it there against the keyboard and the pad (docs/UI.md -> "Navigation").
    pointer_moved: bool = false,
    /// The pointer's main button went down this frame.
    click: bool = false,
};

/// Move the focus, press what is focused, and run whatever that raised.
///
/// `nodes` is this screen laid out for the window it is being shown in — the
/// same list the painter draws, so what a person clicks and what they see can
/// never disagree.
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

pub fn handleInput(
    instance: *Instance,
    nodes: []const layout_mod.Node,
    input: Input,
    registry: *const ComponentRegistry,
    game: *World,
    game_bus: *event_bus.Bus,
    outcome: *Outcome,
) void {
    // MOVING the pointer onto a button focuses that button, which is what
    // makes mouse and gamepad feel like one thing rather than two. A pointer
    // at rest does nothing: the live drive of 2026-09-24 found a mouse left
    // over Play pinning the focus there, so neither the d-pad nor the arrow
    // keys could move it (the focus walked, and the hover walked it back on
    // the next frame).
    const hovered_entity: ?Entity = if (input.pointer) |point| navigation.hit(nodes, point[0], point[1]) else null;
    for (instance.world.entitiesWith(components.Button)) |btn_entity| {
        if (instance.world.getComponentMut(btn_entity, components.Button)) |btn| {
            btn.hovered = (hovered_entity != null and hovered_entity.? == btn_entity);
        }
    }
    if (input.pointer) |point| {
        if (input.pointer_moved) {
            if (navigation.hit(nodes, point[0], point[1])) |entity| {
                focusOn(instance, nodes, entity, game_bus);
            }
        }
    }
    if (!instance.focus_seeded or !navigation.isFocusable(nodes, instance.focus)) {
        if (navigation.first(nodes)) |entity| focusOn(instance, nodes, entity, game_bus);
        instance.focus_seeded = true;
    }
    if (input.up) walk(instance, nodes, .up, game_bus);
    if (input.down) walk(instance, nodes, .down, game_bus);
    if (input.left) walk(instance, nodes, .left, game_bus);
    if (input.right) walk(instance, nodes, .right, game_bus);

    // Two ways to press: the accept action (keyboard, gamepad) presses whatever
    // has the focus, and a pointer click presses what is UNDER the pointer.
    // They are `or`, never one overriding the other -- a click somewhere empty
    // must not swallow a keyboard press in the same frame.
    var pressed = input.accept;
    if (input.click) {
        const point = input.pointer orelse [2]f32{ -1, -1 };
        // What is under the pointer is what the click presses — focused
        // first, because a resting pointer no longer drags the focus along
        // and the keyboard may have walked it elsewhere since.
        if (navigation.hit(nodes, point[0], point[1])) |entity| {
            focusOn(instance, nodes, entity, game_bus);
            pressed = true;
        }
    }
    if (pressed and instance.focus != null_entity) {
        instance.bus.emitAbout(.click, instance.focus, null_entity, 0);
    }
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
    var ctx = reactions.Context{
        .world = &instance.world,
        .registry = registry,
        .bus = &instance.bus,
        .game = game,
        .game_bus = game_bus,
        .sound = outcome.hooks.sound,
        .rumble = outcome.hooks.rumble,
        .pad_light = outcome.hooks.pad_light,
        .cue = outcome.hooks.cue,
    };
    reactions.run(&ctx);
    const picked = save_slots.react(&ctx, instance.bus.queue.items, back);
    outcome.absorbPicked(&picked);
    // A level select's pick: a level start, through the same context.
    level_select.react(&ctx, instance.bus.queue.items);
    outcome.absorb(&ctx);
}

/// Say a screen came up, so a `screen_shown` row can start the music. It is
/// queued for the NEXT frame because a screen is shown between frames (from an
/// op, or from a row that ran during the last drain), and this frame's queue is
/// about to be cleared by `beginFrame`.
pub fn announce(instance: *Instance, event_name: []const u8) void {
    const root = layout_mod.rootOf(&instance.world) orelse return;
    var event = event_bus.Event{ .kind = .custom, .source = root };
    event.setName(event_name);
    instance.bus.emitNextFrame(event);
}

fn walk(instance: *Instance, nodes: []const layout_mod.Node, direction: navigation.Direction, game_bus: *event_bus.Bus) void {
    const next = navigation.move(nodes, instance.focus, direction) orelse return;
    focusOn(instance, nodes, next, game_bus);
}

fn focusOn(instance: *Instance, nodes: []const layout_mod.Node, entity: Entity, _: *event_bus.Bus) void {
    if (instance.focus == entity) return;
    if (!navigation.isFocusable(nodes, entity)) return;
    instance.focus = entity;
    instance.focus_seeded = true;
    instance.bus.emitAbout(.focus, entity, null_entity, 0);
}

test {
    _ = @import("stack_tests.zig");
}
