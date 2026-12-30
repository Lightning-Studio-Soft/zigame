//! **A Session's whole simulation state as bytes, and back** (docs/NETWORKING.md
//! → "Rollback"): the world (`ecs/world_snapshot.zig`), the frame counter and
//! the simulated clock, the scene fade, every player slot's input snapshot
//! (the edges `pressed` and `released` are made of), and the scripts
//! (`scripting/snapshot.zig`: `self.state`, environments, upvalues, timers,
//! listeners, queued events, `math.random`), the events waiting for the next
//! frame's reaction rows, which scenes are loaded and the level being played
//! (`gameflow_ops.Moment`), the words on the screen (`subtitle_ops.Moment`:
//! for the eye, but gone with the tick that said them), every crowd's rows
//! and clock (`crowd.Crowds.serialize`: a crowd lives outside the ECS, so the
//! world's bytes alone left a taken-back frame's units walking on until
//! 2026-10-01), and the effects that play (`effects/rewind.zig`: a script asks
//! whether one still does; their particles, which nobody can ask about, go on).
//! Rollback takes one every tick and
//! puts one back when a remote input turns out to differ from the guess.
//!
//! **Physics goes back too** (docs/PHYSICS.md → "Going back a few ticks").
//! `begin`, at the match's first tick, puts the scene's simulation in memory
//! of its own, and every capture copies it: bodies, contacts, joints,
//! characters, vehicles, ropes, and which ground stands in it. A scene that
//! has made no body yet copies none of it. What cannot be carried is refused
//! with a sentence (`physicsRefusal`), so a project learns it on the first
//! tick and not from a desync.
//!
//! **So do the agents** (docs/NAVIGATION.md → "Over a network"): their ways, whose
//! turn it is at a door, and the ground that is built for them (`Session.nav`,
//! `nav/rewind.zig`). A scene without a `NavAgent` copies nothing for them.
//!
//! **Cloth stays behind.** It is for the eye: each machine moves its own,
//! once a tick and never again for a tick that is run again, and a rule that
//! asks where a garment is gets no answer (`Cloths.for_show`). Only a floating
//! origin that goes back takes it along (`procgen_ops.originWentBack`).
//!
//! **The screens the game shows go back** (`ui/stack.zig` → `Moment`): which are
//! up, for one may stop the world. What is on them does not, nor does a menu
//! of this person's own, which is no part of the match.
//!
//! Not carried, and said so here: the event trace and the perf timings (a
//! rollback's re-simulated frames are in them, which is the truth), and the
//! audio mixer (output only).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const world_snapshot = @import("../ecs/world_snapshot.zig");
const scripting = @import("../scripting/scripting.zig");
const input_snapshot = @import("../scripting/input.zig");
const harness = @import("../harness/harness.zig");
const effects = @import("../effects/effects.zig");
const event_bus = @import("../components/event_bus.zig");
const action_ops = @import("../ops/action_ops.zig");
const physics = @import("../physics/physics.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const log = @import("../util/log.zig").scoped(.net);
const procgen_ops = @import("../ops/procgen_ops.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");
const crowd_ops = @import("../ops/crowd_ops.zig");
const subtitle_ops = @import("../ops/subtitle_ops.zig");
const input_ops = @import("../ops/input_ops.zig");
const nav_ops = @import("../ops/nav_ops.zig");
const story_ops = @import("../ops/story_ops.zig");
const nav_rewind = @import("../nav/rewind.zig");
const ui = @import("../ui/mod.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const WorldSnapshot = world_snapshot.WorldSnapshot;
const LuaSnapshot = scripting.snapshot.Snapshot;
const InputSnapshot = input_snapshot.InputSnapshot;

pub const CaptureError = error{
    OutOfMemory,
    /// The scene's physics cannot be put back (`physicsRefusal` says why).
    PhysicsInTheScene,
    /// A scene change is queued for the end of the frame: not a state one
    /// can come back to.
    SceneChangePending,
    /// `capture` was called from inside a script call.
    ScriptRunning,
};

pub const RestoreError = error{
    OutOfMemory,
    /// The world's bytes are not a capture (never for a capture this session made).
    Malformed,
    ScriptRunning,
};

pub const StateSnapshot = struct {
    allocator: Allocator,
    world: WorldSnapshot,
    frame: u64,
    photo_limits: @import("../ops/photo_ops.zig").Limits,
    elapsed: f32,
    scene_fade: ops_mod.SceneFade,
    /// What a script turns that is no component: how fast the game goes (it can
    /// ask), the mouse, and that the game ends.
    time_scale: f32,
    cursor_locked: bool,
    cursor_visible: bool,
    quit_requested: bool,
    /// Every slot's input snapshot, 1 … `max_players`.
    inputs: [input_snapshot.max_players]InputSnapshot,
    /// What the rows a map of many actions lends those snapshots held
    /// (`input_ops.InputRows`): a snapshot's copy shares them, so they are
    /// copied too. Null for an ordinary game.
    rows: ?input_ops.InputRows = null,
    lua: ?LuaSnapshot,
    /// The state digest at capture (the frame's start), so a driver compares
    /// timelines without walking the world again.
    digest: u64,
    /// Every procedural world, and how long its edit log was: a dig on a frame that
    /// is taken back is forgotten with it, and none from before (docs/PROCGEN.md).
    edit_marks: procgen_ops.EditMarks = .{},
    /// Every crowd's rows and clock (`Crowds.serialize`), or null when the
    /// scene has none.
    crowds: ?[]u8 = null,
    /// The scenes that are loaded, the level being played and its clock.
    level: gameflow_ops.Moment,
    /// What was on the screen in words, and still to come.
    words: subtitle_ops.Moment,
    /// The screens that were up.
    screens: ui.stack.Moment = .{},
    /// Which of them a film put up, and takes down again.
    film_screens: []story_ops.Stories.Shown = &.{},
    /// The sounds films had started, which the mixer has again (`audio/kept.zig`).
    film_sounds: []story_ops.Stories.Sounding = &.{},
    /// What this frame said and the next frame's reaction rows hear.
    waiting: []event_bus.Event = &.{},
    /// Every effect that plays, but for its particles.
    effects: effects.rewind.Saved = .{},
    /// The number each slot's next action takes: it is in its seed.
    next_actions: [action_ops.max_slots]u32 = @splat(1),
    /// How many cues had been played.
    cues_played: u64 = 0,
    /// The simulation, or null in a session without one.
    simulation: ?Simulation = null,
    /// The agents, or null while there has been none.
    agents: ?nav_rewind.Moment = null,

    /// What moves bodies, all of it.
    const Simulation = struct {
        world: physics.PhysicsWorld.Moment,
        kit: ?physics.kit.Kit.Moment,
        ground: procgen_ops.GroundMarks,
    };

    /// Capture `session`'s state. Between ticks only.
    pub fn capture(allocator: Allocator, session: *Session) CaptureError!*StateSnapshot {
        var refusal_buffer: [refusal_len]u8 = undefined;
        if (physicsRefusal(session, &refusal_buffer) != null) return error.PhysicsInTheScene;
        if (session.pending_scene_count != 0) return error.SceneChangePending;
        const simulation = session.physics;
        if (simulation != null and !simulation.?.canGoBack()) try begin(session);
        if (!session.nav.goes_back) session.nav.startRewinding();
        session.nav.agents.noteBirths(&session.world);
        const self = try allocator.create(StateSnapshot);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .world = try WorldSnapshot.capture(allocator, &session.world),
            .frame = session.frame,
            .photo_limits = session.photos.limits,
            .elapsed = session.elapsed,
            .scene_fade = session.scene_fade,
            .time_scale = session.time_scale,
            .cursor_locked = session.cursor_locked,
            .cursor_visible = session.cursor_visible,
            .quit_requested = session.quit_requested,
            .inputs = undefined,
            .lua = null,
            .digest = session.stateDigest(),
            .level = undefined,
            .words = undefined,
            .next_actions = session.actions.next,
            .cues_played = session.cues.played,
        };
        errdefer self.world.deinit(allocator);
        self.edit_marks = try procgen_ops.editMarks(session, allocator);
        errdefer self.edit_marks.deinit(session, allocator);
        self.level = try .of(allocator, session);
        errdefer self.level.deinit(allocator);
        self.words = try .of(allocator, session);
        errdefer self.words.deinit(allocator);
        self.screens = try session.screens.save();
        errdefer session.screens.forget(&self.screens);
        self.film_screens = try allocator.dupe(story_ops.Stories.Shown, session.stories.screens.items);
        errdefer allocator.free(self.film_screens);
        self.film_sounds = try allocator.dupe(story_ops.Stories.Sounding, session.stories.sounds.items);
        errdefer allocator.free(self.film_sounds);
        if (session.crowds.count() > 0) {
            self.crowds = session.crowds.serialize(allocator) catch return error.OutOfMemory;
        }
        errdefer if (self.crowds) |crowd_bytes| allocator.free(crowd_bytes);
        self.waiting = try allocator.dupe(event_bus.Event, session.bus.waiting());
        errdefer allocator.free(self.waiting);
        self.effects = try effects.rewind.save(&session.effects, &session.world, allocator);
        errdefer self.effects.deinit(allocator);
        var slot: u8 = 1;
        while (slot <= input_snapshot.max_players) : (slot += 1) {
            self.inputs[slot - 1] = if (session.playerInput(slot)) |live| live.* else .{};
        }
        if (session.input_rows.shape.any()) self.rows = try session.input_rows.clone(allocator);
        errdefer if (self.rows) |*rows| rows.deinit(allocator);
        if (simulation) |bodies| {
            var ground = try procgen_ops.groundMarks(session, allocator);
            errdefer ground.deinit(allocator);
            self.simulation = .{
                .world = try bodies.save(&session.world),
                .kit = if (session.kit) |*kit| kit.save() else null,
                .ground = ground,
            };
        }
        errdefer if (self.simulation) |*saved| {
            session.physics.?.forget(saved.world);
            saved.ground.deinit(allocator);
        };
        self.agents = try nav_rewind.save(&session.nav);
        errdefer if (self.agents) |saved| nav_rewind.forget(&session.nav, saved);
        if (session.scripts) |scripts| {
            self.lua = LuaSnapshot.capture(allocator, scripts) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ScriptRunning => return error.ScriptRunning,
            };
        }
        return self;
    }

    /// Release the capture (`session` is the one captured).
    pub fn destroy(self: *StateSnapshot, session: *Session) void {
        const allocator = self.allocator;
        self.world.deinit(allocator);
        self.edit_marks.deinit(session, allocator);
        self.level.deinit(allocator);
        self.words.deinit(allocator);
        session.screens.forget(&self.screens);
        allocator.free(self.film_screens);
        allocator.free(self.film_sounds);
        if (self.lua) |*lua| {
            if (session.scripts) |scripts| lua.deinit(scripts);
        }
        if (self.rows) |*rows| rows.deinit(allocator);
        if (self.crowds) |crowd_bytes| allocator.free(crowd_bytes);
        if (self.simulation) |*saved| {
            if (session.physics) |simulation| simulation.forget(saved.world);
            saved.ground.deinit(allocator);
        }
        if (self.agents) |saved| nav_rewind.forget(&session.nav, saved);
        allocator.free(self.waiting);
        self.effects.deinit(allocator);
        allocator.destroy(self);
    }

    /// Put the session back as captured: the world first (the scripts and the
    /// crowds find their entities in it), then what plays on those and the
    /// scenes it is made of, then the
    /// scripts, the crowds' rows, then the counters and inputs.
    pub fn restore(self: *const StateSnapshot, session: *Session) RestoreError!void {
        const origin = floating_origin.placeOf(&session.world);
        self.world.restore(&session.world) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
        // Before anything else is made in it: an id that is handed out from
        // here on is another entity's.
        try effects.rewind.restore(&session.effects, &self.effects, &session.world);
        try gameflow_ops.goBack(session, &self.level);
        try subtitle_ops.goBack(session, &self.words);
        try session.screens.goBack(&self.screens);
        try session.stories.goBack(self.film_screens, self.film_sounds);
        if (self.lua) |*lua| {
            if (session.scripts) |scripts| try lua.restore(scripts);
        }
        // The crowds follow the restored world (one made or dropped on the
        // other timeline is dropped or made again), then take their rows back.
        if (self.crowds != null or session.crowds.count() > 0) crowd_ops.sync(session);
        if (self.crowds) |crowd_bytes| {
            session.crowds.restore(crowd_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Malformed,
            };
        }
        procgen_ops.rewindEdits(session, &self.edit_marks);
        if (self.simulation) |*saved| {
            const whole = if (session.physics) |simulation| simulation.goBack(&saved.world, &session.world) else false;
            if (session.kit) |*kit| if (saved.kit) |moment| kit.goBack(moment, whole);
            try procgen_ops.rewindGround(session, &saved.ground, whole);
        }
        nav_ops.goBack(session, if (self.agents) |*saved| saved else null);
        session.cloths.wentBack(&session.world);
        session.waters.rebind(&session.world);
        procgen_ops.originWentBack(session, origin);
        session.frame = self.frame;
        session.photos.limits = self.photo_limits;
        session.photos.pending = null;
        session.actions.next = self.next_actions;
        session.cues.wentBackTo(self.cues_played);
        session.elapsed = self.elapsed;
        session.scene_fade = self.scene_fade;
        session.time_scale = self.time_scale;
        session.cursor_locked = self.cursor_locked;
        session.cursor_visible = self.cursor_visible;
        session.quit_requested = self.quit_requested;
        var slot: u8 = 1;
        while (slot <= input_snapshot.max_players) : (slot += 1) {
            if (session.playerInput(slot)) |live| live.* = self.inputs[slot - 1];
        }
        input_ops.restoreRows(session, if (self.rows) |*rows| rows else null);
        // Nothing emitted on the other timeline may be delivered on this one, and what
        // this one had said by then still is.
        try session.bus.restoreWaiting(self.waiting);
        session.pending_scene_count = 0;
    }

    /// What the scripts' half could not carry (functions kept as they were,
    /// coroutines cancelled), naming the script each time.
    pub fn warnings(self: *const StateSnapshot) []const scripting.snapshot.Warning {
        const lua = self.lua orelse return &.{};
        return lua.warnings;
    }

    /// Bytes the capture holds (the world's, the scripts', the crowds', the
    /// agents', the effects' and the simulation's).
    pub fn bytes(self: *const StateSnapshot) usize {
        return self.world.len() + (if (self.lua) |lua| lua.len() else 0) + (if (self.crowds) |crowd_bytes| crowd_bytes.len else 0) +
            std.mem.sliceAsBytes(self.waiting).len + (if (self.agents) |*saved| saved.bytes() else 0) + self.effects.len() + self.physicsBytes();
    }

    /// Of those, the simulation's.
    pub fn physicsBytes(self: *const StateSnapshot) usize {
        const saved = &(self.simulation orelse return 0);
        return saved.world.bytes();
    }
};

/// **A match that can go back starts**: at its first tick, on every machine.
/// The simulation is a new one there, its bodies at rest where their
/// `Transform`s say, whatever this machine did before; the agents look for
/// their ways anew; cloth is for the eye from here on, and no script changes fur.
pub fn begin(session: *Session) error{OutOfMemory}!void {
    session.cloths.for_show = true;
    session.world.fur_edits.fixed = true;
    session.nav.startRewinding();
    const simulation = session.physics orelse return;
    simulation.startRewinding() catch |err| {
        if (err != error.OutOfMemory) log.err("net: the physics engine did not start again ({s})", .{@errorName(err)});
        return error.OutOfMemory;
    };
    session.procgen.bodies_stale = true;
    if (session.kit) |*kit| try kit.ropes.standIn(simulation.memory().?);
}

/// The match is over, and its saves are gone: a rule may read cloth again and change fur, and
/// from the next level or Stop on the simulation is an ordinary one, and so is
/// the navigation.
pub fn end(session: *Session) void {
    session.cloths.for_show = false;
    session.world.fur_edits.fixed = false;
    session.nav.stopRewinding();
    const simulation = session.physics orelse return;
    if (!simulation.canGoBack()) return;
    // Without room for the ropes' table elsewhere it stays as it is.
    if (session.kit) |*kit| kit.ropes.standIn(session.allocator) catch return;
    simulation.stopRewinding();
}

/// Room for the longest sentence of `physicsRefusal`.
pub const refusal_len = 240;

/// Why this scene cannot roll back, or null when it can. Written into
/// `buffer`.
pub fn physicsRefusal(session: *Session, buffer: []u8) ?[]const u8 {
    if (session.nav.outgrown()) return std.fmt.bufPrint(buffer, "what the agents and their ground change from tick to tick outgrew the {d} MB a rollback match copies: fewer agents, or host with the state_sync model", .{megabytesOf(nav_rewind.capacity)}) catch buffer[0..0];
    const simulation = session.physics orelse return null;
    if (!simulation.outgrown()) return null;
    return std.fmt.bufPrint(buffer, "the physics simulation outgrew the {d} MB a rollback match copies every tick: fewer bodies, or host with the state_sync model", .{megabytesOf(physics.rewind_capacity)}) catch buffer[0..0];
}

fn megabytesOf(comptime bytes: usize) usize {
    return comptime std.math.divCeil(usize, bytes, 1024 * 1024) catch unreachable;
}

/// The world digest of the live session, as the netcode compares them.
pub fn liveDigest(session: *Session) u64 {
    return harness.worldDigest(&session.world, &session.registry);
}

test {
    _ = @import("state_snapshot_tests.zig");
    _ = @import("rollback_fall_tests.zig");
    _ = @import("rollback_ground_tests.zig");
    _ = @import("rollback_level_tests.zig");
    _ = @import("rollback_nav_ground_tests.zig");
    _ = @import("rollback_nav_match_tests.zig");
    _ = @import("rollback_nav_tests.zig");
    _ = @import("rollback_screens_tests.zig");
    _ = @import("rollback_tour_tests.zig");
}
