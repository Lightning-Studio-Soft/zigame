//! **A Session's whole simulation state as bytes, and back** (docs/NETWORKING.md
//! → "Rollback"): the world (`ecs/world_snapshot.zig`), the frame counter and
//! the simulated clock, the scene fade, every player slot's input snapshot
//! (the edges `pressed` and `released` are made of), and the scripts
//! (`scripting/snapshot.zig`: `self.state`, environments, upvalues, timers,
//! listeners, queued events, `math.random`), the events waiting for the next
//! frame's reaction rows, and every crowd's rows and clock
//! (`crowd.Crowds.serialize`: a crowd lives outside the ECS, so the world's
//! bytes alone left a taken-back frame's units walking on until 2026-10-01).
//! Rollback takes one every tick and
//! puts one back when a remote input turns out to differ from the guess.
//!
//! **Physics-free scenes only, in this phase.** Jolt and Box2D keep their
//! state on their own heaps and a body's velocity is not in any component;
//! Jolt's state recorder is Phase 26. `capture` refuses a scene carrying a
//! physics component with a sentence naming it and how many
//! (`physicsRefusal`), so a project that cannot roll back learns it on the
//! first tick, not from a desync.
//!
//! Not carried, and said so here: the screens stack (a screen the game shows
//! or hides, which both peers do from the same inputs, or a menu of this
//! person's own, which is no part of the match), the event trace and
//! the perf timings (a rollback's re-simulated frames are in them, which is
//! the truth), and the audio mixer (output only).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const world_snapshot = @import("../ecs/world_snapshot.zig");
const scripting = @import("../scripting/scripting.zig");
const input_snapshot = @import("../scripting/input.zig");
const harness = @import("../harness/harness.zig");
const event_bus = @import("../components/event_bus.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const crowd_ops = @import("../ops/crowd_ops.zig");
const input_ops = @import("../ops/input_ops.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const WorldSnapshot = world_snapshot.WorldSnapshot;
const LuaSnapshot = scripting.snapshot.Snapshot;
const InputSnapshot = input_snapshot.InputSnapshot;

/// The components a rollback cannot carry (their state lives in a physics
/// engine's own heap, or for a `Cloth` in the cloth side table, which a
/// restored frame would point into after it was freed).
pub const physics_components = [_][]const u8{ "RigidBody", "Collider", "CharacterBody", "Joint", "Vehicle", "Buoyancy", "Cloth" };

pub const CaptureError = error{
    OutOfMemory,
    /// The scene carries a physics component (`physicsRefusal` says which).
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
    elapsed: f32,
    scene_fade: ops_mod.SceneFade,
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
    /// How long every procedural world's edit log was: a dig on a frame
    /// that is taken back is forgotten with it (docs/PROCGEN.md).
    edit_marks: procgen_ops.EditMarks = .{},
    /// Every crowd's rows and clock (`Crowds.serialize`), or null when the
    /// scene has none.
    crowds: ?[]u8 = null,
    /// What this frame said and the next frame's reaction rows hear.
    waiting: []event_bus.Event = &.{},

    /// Capture `session`'s state. Between ticks only.
    pub fn capture(allocator: Allocator, session: *Session) CaptureError!*StateSnapshot {
        var refusal_buffer: [160]u8 = undefined;
        if (physicsRefusal(session, &refusal_buffer) != null) return error.PhysicsInTheScene;
        if (session.pending_scene_count != 0) return error.SceneChangePending;
        const self = try allocator.create(StateSnapshot);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .world = try WorldSnapshot.capture(allocator, &session.world),
            .frame = session.frame,
            .elapsed = session.elapsed,
            .scene_fade = session.scene_fade,
            .inputs = undefined,
            .lua = null,
            .digest = session.stateDigest(),
            .edit_marks = procgen_ops.editMarks(session),
        };
        errdefer self.world.deinit(allocator);
        if (session.crowds.count() > 0) {
            self.crowds = session.crowds.serialize(allocator) catch return error.OutOfMemory;
        }
        errdefer if (self.crowds) |crowd_bytes| allocator.free(crowd_bytes);
        self.waiting = try allocator.dupe(event_bus.Event, session.bus.waiting());
        errdefer allocator.free(self.waiting);
        var slot: u8 = 1;
        while (slot <= input_snapshot.max_players) : (slot += 1) {
            self.inputs[slot - 1] = if (session.playerInput(slot)) |live| live.* else .{};
        }
        if (session.input_rows.shape.any()) self.rows = try session.input_rows.clone(allocator);
        errdefer if (self.rows) |*rows| rows.deinit(allocator);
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
        if (self.lua) |*lua| {
            if (session.scripts) |scripts| lua.deinit(scripts);
        }
        if (self.rows) |*rows| rows.deinit(allocator);
        if (self.crowds) |crowd_bytes| allocator.free(crowd_bytes);
        allocator.free(self.waiting);
        allocator.destroy(self);
    }

    /// Put the session back as captured: the world first (the scripts and the
    /// crowds find their entities in it), then the scripts, the crowds' rows,
    /// then the counters and inputs.
    pub fn restore(self: *const StateSnapshot, session: *Session) RestoreError!void {
        self.world.restore(&session.world) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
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
        session.frame = self.frame;
        session.elapsed = self.elapsed;
        session.scene_fade = self.scene_fade;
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

    /// Bytes the capture holds (the world's, the scripts' and the crowds').
    pub fn bytes(self: *const StateSnapshot) usize {
        return self.world.len() + (if (self.lua) |lua| lua.len() else 0) + (if (self.crowds) |crowd_bytes| crowd_bytes.len else 0) + std.mem.sliceAsBytes(self.waiting).len;
    }
};

/// Why this scene cannot roll back, or null when it can: "the scene carries
/// 3 RigidBody and 2 Collider components: rollback needs a physics-free
/// scene (Jolt's state is Phase 26)". Written into `buffer`.
pub fn physicsRefusal(session: *Session, buffer: []u8) ?[]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var found: usize = 0;
    for (physics_components) |name| {
        const meta = session.registry.getMetaByName(name) orelse continue;
        const store = session.world.getStore(meta.type_id) orelse continue;
        const count = store.len();
        if (count == 0) continue;
        writer.print("{s}{d} {s}", .{ if (found == 0) "the scene carries " else " and ", count, name }) catch break;
        found += 1;
    }
    if (found == 0) return null;
    writer.writeAll(" components: rollback needs a physics-free scene (Jolt's state is Phase 26)") catch {};
    return writer.buffered();
}

/// The world digest of the live session, as the netcode compares them.
pub fn liveDigest(session: *Session) u64 {
    return harness.worldDigest(&session.world, &session.registry);
}

test {
    _ = @import("state_snapshot_tests.zig");
}
