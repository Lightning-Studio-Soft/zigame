//! **A chunk that fails changes nothing** (docs/SCRIPTING.md → "The agent's
//! Lua"): what the agent's `run_lua` chunk did before its error is taken back,
//! so the chunk, corrected and sent again, makes each thing once.
//!
//! **The way back is a rollback's** (`ecs/world_snapshot.zig`, the netcode's):
//! the world as bytes, taken before the chunk and put back after it fails. Ids,
//! parents, the order of siblings and the state no scene file spells (a
//! particle pool, a timer part-way) come back exactly, so a running game goes
//! on digest for digest, as if the chunk had never run. The other ways lose
//! something: the scene JSON Stop restores starts every timer over, an undo
//! takes back a whole checkpoint with the rest of the turn's work in it, and
//! the edit trail is a list to read, not a way back.
//!
//! Beside the world, whatever else a script call can reach: the bodies, the
//! crowds' units, the digs in a planet, the shown screens and the tables of
//! their lists, events, scene and level changes still waiting for the frame's
//! end, the fade, the time scale, the cursor, the controllers' seats and
//! `math.random`.
//!
//! **What keeps something by entity must not notice.** A body, a sound, a
//! chunk of the ground belongs to an entity that was destroyed and is back:
//! each id has its old birth again (`EntityTable.putBirthsBack`), and while
//! the chunk runs no body, no crowd and no ground is destroyed
//! (`PhysicsWorld.beginTrial`, `Crowds.beginTrial`, `Registry.beginTrial`).
//! No screen is either (`ui.Stack.beginTrial`): what the player has typed,
//! scrolled, chosen and moved on it is in none of its widgets.
//!
//! **What left the game stays**, and the answer names the calls (`isLasting`):
//! a save is a file, a sound was heard, a message was sent. A cloth keeps the
//! push it got. A call this file does not know is named too.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const crowd_ops = @import("crowd_ops.zig");
const cloth_ops = @import("cloth_ops.zig");
const local_players = @import("../runtime/local_players.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const reactions_mod = @import("../components/reactions.zig");
const save_mod = @import("../save/save.zig");
const scripting = @import("../scripting/scripting.zig");
const ui = @import("../ui/mod.zig");
const world_snapshot = @import("../ecs/world_snapshot.zig");

const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Event = components.event_bus.Event;
const Session = ops_mod.Session;
const WorldSnapshot = world_snapshot.WorldSnapshot;
const WritingCalls = scripting.WritingCalls;
const log = @import("../util/log.zig").scoped(.ops);

/// The calls whose effect `Before` holds. A group (`zigame.physics.`) is one
/// whose state is in the world, the bodies or the crowds; what the session
/// keeps beside them is here call by call. Whoever adds a call puts it here
/// once a test shows that it comes back; until then the answer names it.
const held_calls = [_][]const u8{
    "entity:",
    "zigame.world.",
    "zigame.spawn",
    "zigame.vars.",
    "zigame.emit",
    "zigame.tilemap.",
    "zigame.particles.",
    "zigame.animation.",
    "zigame.ragdoll.",
    "zigame.camera.",
    "zigame.fight.",
    "zigame.physics.",
    "zigame.crowd.",
    "zigame.planet.",
    "zigame.scene.load",
    "zigame.scene.unload",
    "zigame.scene.set_persistent",
    "zigame.levels.start",
    "zigame.levels.complete",
    "zigame.levels.leave",
    "zigame.save.read",
    "zigame.time.set_scale",
    "zigame.app.quit",
    "zigame.input.set_cursor_locked",
    "zigame.input.set_cursor_visible",
    "zigame.input.local_players(n)",
    "zigame.input.join",
    "zigame.input.leave",
    "zigame.input.enter_context",
    "zigame.input.leave_context",
    "zigame.input.move_controller",
    "zigame.ui.show",
    "zigame.ui.hide",
    "zigame.ui.toggle",
    "zigame.ui.fade",
    "zigame.ui.set_text",
    "zigame.ui.set_image",
    "zigame.ui.set_bar",
    "zigame.ui.set_visible",
    "zigame.ui.set_focus",
    "zigame.ui.set_items",
    "zigame.ui.add_item",
    "zigame.ui.update_item",
    "zigame.ui.remove_item",
    "zigame.ui.clear_items",
    // A script's own: a chunk that calls one is refused.
    "zigame.after",
    "zigame.every",
    "zigame.on",
    "zigame.ui.ask",
};

/// Whether what `call` did in `session` outlives a take-back, as far as this
/// file knows. A dig does where the host of a networked game orders the digs:
/// it was sent to the other machines.
pub fn isLasting(session: *const Session, call: []const u8) bool {
    if (std.mem.startsWith(u8, call, "zigame.planet.") and procgen_ops.digsAreShared(session)) return true;
    for (held_calls) |held| {
        const is_group = switch (held[held.len - 1]) {
            '.', ':' => true,
            else => false,
        };
        if (if (is_group) std.mem.startsWith(u8, call, held) else std.mem.eql(u8, call, held)) return false;
    }
    return true;
}

/// The session as it was before a chunk.
pub const Before = struct {
    allocator: Allocator,
    world: WorldSnapshot,
    /// When each entity was born, in order of id: a body or a sound is kept
    /// for the one it was made for.
    births: []const u64 = &.{},
    /// Null when the session has no physics world.
    bodies: ?[]u8 = null,
    gravity: math.Vec = .{ 0, 0, 0, 0 },
    /// The planets and the volumes, with what was dug in them.
    grounds: ?procgen_ops.WorldsBefore = null,
    screens: std.ArrayList(Screen) = .empty,
    /// The rows of every list on them.
    tables: ?ui.data.Store = null,
    events: Events = .{},
    /// How many events the scripts' own queue held.
    script_events: usize = 0,
    random: ?[4]u64 = null,
    scene_fade: ops_mod.SceneFade,
    time_scale: f32,
    quit_requested: bool,
    cursor_locked: bool,
    cursor_visible: bool,
    pending_scenes: [reactions_mod.max_scene_requests]reactions_mod.SceneRequest,
    pending_scene_count: u8,
    pending_save_load: [save_mod.max_slot_len + 1]u8,
    pending_save_load_len: u8,
    pending_levels: u8,
    controllers: local_players.Controllers,
    /// What `restore` did not get back, in the words of the chunk's answer.
    lost: [4][]const u8 = undefined,
    lost_count: usize = 0,

    /// One bus's queued events.
    const Events = struct {
        queue: []Event = &.{},
        next: []Event = &.{},
        dropped: u32 = 0,

        fn of(allocator: Allocator, bus: *const components.EventBus) error{OutOfMemory}!Events {
            const queue = try allocator.dupe(Event, bus.queue.items);
            errdefer allocator.free(queue);
            return .{ .queue = queue, .next = try allocator.dupe(Event, bus.next.items), .dropped = bus.dropped };
        }

        /// Room for `putBack`, which then cannot fail.
        fn makeRoom(self: *const Events, bus: *components.EventBus) error{OutOfMemory}!void {
            try bus.queue.ensureTotalCapacity(bus.allocator, self.queue.len);
            try bus.next.ensureTotalCapacity(bus.allocator, self.next.len);
        }

        fn putBack(self: *const Events, bus: *components.EventBus) error{OutOfMemory}!void {
            bus.clear();
            try bus.queue.appendSlice(bus.allocator, self.queue);
            try bus.next.appendSlice(bus.allocator, self.next);
            bus.dropped = self.dropped;
        }

        fn deinit(self: *Events, allocator: Allocator) void {
            allocator.free(self.queue);
            allocator.free(self.next);
        }
    };

    /// What a chunk can write on one shown screen. The screen itself is the
    /// one it was: the stack gives it back (`ui.Stack.undoTrial`).
    const Screen = struct {
        instance: *ui.Instance,
        world: WorldSnapshot,
        /// The world's own then: one nobody wrote to is left alone.
        revision: u64,
        events: Events,
        written: ui.view.View.Written,
        focus: Entity,
        focus_seeded: bool,
        own: bool,

        fn of(allocator: Allocator, instance: *ui.Instance) error{OutOfMemory}!Screen {
            var world = try WorldSnapshot.capture(allocator, &instance.world);
            errdefer world.deinit(allocator);
            var events = try Events.of(allocator, &instance.bus);
            errdefer events.deinit(allocator);
            return .{
                .instance = instance,
                .world = world,
                .revision = instance.world.write_revision,
                .events = events,
                .written = try .of(&instance.view),
                .focus = instance.focus,
                .focus_seeded = instance.focus_seeded,
                .own = instance.own,
            };
        }

        /// Room for `putBack`, which then cannot fail.
        fn makeRoom(self: *const Screen) world_snapshot.RestoreError!void {
            if (self.instance.world.write_revision != self.revision) try self.world.makeRoom(&self.instance.world);
            try self.events.makeRoom(&self.instance.bus);
        }

        fn putBack(self: *Screen) world_snapshot.RestoreError!void {
            const instance = self.instance;
            if (instance.world.write_revision != self.revision) try self.world.restore(&instance.world);
            try self.events.putBack(&instance.bus);
            instance.focus = self.focus;
            instance.focus_seeded = self.focus_seeded;
            instance.own = self.own;
            instance.view.putBack(&self.written);
        }

        fn deinit(self: *Screen, allocator: Allocator) void {
            self.world.deinit(allocator);
            self.events.deinit(allocator);
            self.written.deinit(allocator);
        }
    };

    /// Remember `session`, and have its bodies and its crowds set aside rather
    /// than destroyed until `restore` or `keep`. `deinit` frees it.
    pub fn take(session: *Session) error{OutOfMemory}!Before {
        const allocator = session.allocator;
        var self: Before = .{
            .allocator = allocator,
            .world = try .capture(allocator, &session.world),
            .scene_fade = session.scene_fade,
            .time_scale = session.time_scale,
            .quit_requested = session.quit_requested,
            .cursor_locked = session.cursor_locked,
            .cursor_visible = session.cursor_visible,
            .pending_scenes = session.pending_scenes,
            .pending_scene_count = session.pending_scene_count,
            .pending_save_load = session.pending_save_load,
            .pending_save_load_len = session.pending_save_load_len,
            .pending_levels = session.gameflow.pending_count,
            .controllers = session.controllers,
        };
        errdefer self.deinit();
        self.births = try session.world.entity_table.aliveBirths(allocator);
        self.grounds = try .take(session);
        try session.crowds.beginTrial();
        errdefer session.crowds.keepTrial();
        try self.screens.ensureTotalCapacityPrecise(allocator, session.screens.shown().len);
        for (session.screens.shown()) |instance| self.screens.appendAssumeCapacity(try .of(allocator, instance));
        self.tables = try session.screen_state.tables.copy();
        self.events = try .of(allocator, &session.bus);
        if (session.scripts) |scripts| {
            self.script_events = scripts.pending.items.len;
            self.random = if (scripting.snapshot.randomState(scripts)) |state| state.* else null;
        }
        if (session.physics) |bodies| {
            self.gravity = bodies.getGravity();
            self.bodies = try bodies.saveState(allocator);
        }
        // Nothing fails from here on, so no trial is left open.
        try session.screens.beginTrial();
        if (session.physics) |bodies| bodies.beginTrial();
        return self;
    }

    /// The chunk did what it was asked to: what it broke is gone for good, and
    /// a screen it took down goes.
    pub fn keep(_: *const Before, session: *Session) void {
        session.crowds.keepTrial();
        if (session.physics) |bodies| bodies.keepTrial();
        session.screens.keepTrial();
    }

    /// Free what was remembered.
    pub fn deinit(self: *Before) void {
        self.world.deinit(self.allocator);
        self.allocator.free(self.births);
        if (self.grounds) |*grounds| grounds.deinit();
        if (self.bodies) |bytes| self.allocator.free(bytes);
        for (self.screens.items) |*screen| screen.deinit(self.allocator);
        self.screens.deinit(self.allocator);
        if (self.tables) |*tables| tables.deinit();
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    /// Put `session` back. `calls` is what the chunk called: with nothing that
    /// changes the game there is only `math.random`, which no binding sees.
    /// The memory comes first: where there is none, the session stays as the
    /// chunk left it, and nothing of it is taken back.
    pub fn restore(self: *Before, session: *Session, calls: *const WritingCalls) world_snapshot.RestoreError!void {
        if (!calls.isEmpty()) {
            errdefer self.keep(session);
            try self.world.makeRoom(&session.world);
            try self.events.makeRoom(&session.bus);
            if (calls.anyStartsWith("zigame.ui.")) for (self.screens.items) |*screen| try screen.makeRoom();
        }
        const bodies_are_back = if (session.physics) |bodies| bodies.undoTrial() else true;
        session.screens.undoTrial();
        if (session.scripts) |scripts| {
            if (self.random) |saved| {
                if (scripting.snapshot.randomState(scripts)) |state| state.* = saved;
            }
        }
        if (calls.isEmpty()) return session.crowds.keepTrial();
        {
            errdefer session.crowds.keepTrial();
            try self.world.restore(&session.world);
        }
        session.world.entity_table.putBirthsBack(self.births);
        self.restoreBodies(session);
        // A garment made in the chunk goes, one that lost its cloth comes back.
        session.cloths.rebind(&session.world);
        session.waters.rebind(&session.world);
        if (session.play_state == .stopped) {
            cloth_ops.syncStopped(session);
        } else {
            session.cloths.sync(&session.world, &session.animation_library) catch |err| self.lose("the cloths", err);
        }
        if (self.grounds) |*grounds| grounds.putBack(session, bodies_are_back);
        self.restoreCrowds(session);
        if (calls.anyStartsWith("zigame.ui.")) self.restoreScreens(session);
        try self.events.putBack(&session.bus);
        if (session.scripts) |scripts| scripts.dropEventsFrom(self.script_events);
        session.scene_fade = self.scene_fade;
        session.time_scale = self.time_scale;
        session.quit_requested = self.quit_requested;
        session.cursor_locked = self.cursor_locked;
        session.cursor_visible = self.cursor_visible;
        session.pending_scenes = self.pending_scenes;
        session.pending_scene_count = self.pending_scene_count;
        session.pending_save_load = self.pending_save_load;
        session.pending_save_load_len = self.pending_save_load_len;
        session.gameflow.pending_count = self.pending_levels;
        session.controllers = self.controllers;
    }

    /// `what` is not as it was: the log says why, and the chunk's answer names
    /// it with the calls whose effect stays.
    fn lose(self: *Before, what: []const u8, err: anyerror) void {
        log.warn("run_lua: not put back: {s} ({s})", .{ what, @errorName(err) });
        for (self.lost[0..self.lost_count]) |known| if (std.mem.eql(u8, known, what)) return;
        self.lost[self.lost_count] = what;
        self.lost_count += 1;
    }

    /// The bodies where they were, moving as they were. They are the ones that
    /// were there: most of what a chunk does to them waits for the next step,
    /// and what `break_now` or a dig did at once `undoTrial` has undone. Where
    /// it could not, each body goes on from where its entity stands, as fast as
    /// the chunk left it.
    fn restoreBodies(self: *Before, session: *Session) void {
        const bodies = session.physics orelse return;
        bodies.setGravity(self.gravity);
        const bytes = self.bodies orelse return;
        bodies.restoreState(bytes) catch |err| self.lose("the bodies' speeds", err);
    }

    /// The crowds, once the walls and the ground they walk on are back.
    fn restoreCrowds(self: *Before, session: *Session) void {
        const was_synced = session.crowds.undoTrial() catch |err| blk: {
            self.lose("the crowds' units", err);
            break :blk true;
        };
        if (was_synced) crowd_ops.layAgain(session);
    }

    /// What the chunk wrote on the screens there were. They themselves are back
    /// (`undoTrial`), as the player had them.
    fn restoreScreens(self: *Before, session: *Session) void {
        for (self.screens.items) |*screen| {
            screen.putBack() catch |err| self.lose("the screens", err);
        }
        if (self.tables) |*tables| session.screen_state.tables.putBack(tables);
    }
};

test {
    _ = @import("lua_take_back_tests.zig");
    _ = @import("lua_take_back_twin_tests.zig");
    _ = @import("lua_take_back_net_tests.zig");
    _ = @import("lua_take_back_screen_tests.zig");
}
