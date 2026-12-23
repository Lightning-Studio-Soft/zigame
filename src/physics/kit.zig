//! **The physics kit** (docs/PHYSICS.md → "The physics kit"): the parts of
//! Phase 26 that live above the engines — destruction, ropes and impact audio
//! — as one `Kit` a host ticks beside its `PhysicsWorld`. Active ragdolls
//! and grabbing live inside the engines (`jolt_ragdolls.zig`), because they
//! drive constraints and forces the ECS has no words for.
//!
//! The order in a frame, as `Session.tickSystems` and the gate run it:
//!
//! 1. `beforeStep` — before `sync`: ropes build and winch their links, so
//!    the same frame's `sync` gives them bodies;
//! 2. `sync`, `step`, `writeBack` — the engine;
//! 3. `tick` — after `writeBack`: this step's contacts become impact sounds
//!    and shatter breakables (whose pieces get bodies through one extra
//!    `sync`, so they move from the next step).
//!
//! Stop and every scene load `reset` it with the world: the links are gone
//! with the snapshot, nothing is pending, the clock starts again.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const physics_world = @import("world.zig");
const destruction = @import("destruction.zig");
const ropes = @import("ropes.zig");
const impact_audio = @import("impact_audio.zig");

const World = world_mod.World;
const PhysicsWorld = physics_world.PhysicsWorld;
const Entity = @import("../ecs/sparse_set.zig").Entity;

/// One sound the kit asks its host to play.
pub const SoundRequest = impact_audio.Request;

/// Whoever plays it: the Session's `play_sound` path, a test's recorder.
pub const SoundHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, request: SoundRequest) void,
};

/// The kit's state for one host: the pieces' layouts, the ropes' links
/// and the impacts' clock. Made by `init`, freed by `deinit`.
pub const Kit = struct {
    allocator: std.mem.Allocator,
    /// Null plays nothing (a headless host without a mixer).
    sound: ?SoundHook = null,
    destruction: destruction.State,
    ropes: ropes.State,
    /// Seconds of simulation since the last reset, the impacts' cooldown clock.
    clock: f32 = 0,

    /// An empty kit that plays no sound until `sound` is set.
    pub fn init(allocator: std.mem.Allocator) Kit {
        return .{
            .allocator = allocator,
            .destruction = destruction.State.init(allocator),
            .ropes = ropes.State.init(allocator),
        };
    }

    /// Free the layouts and the rope records (the entities are the world's).
    pub fn deinit(self: *Kit) void {
        self.destruction.deinit();
        self.ropes.deinit();
    }

    /// **What the kit knows between two ticks**: the rope links and the
    /// impacts' clock (a break gives its pieces their speed in the same tick).
    /// Good for as long as the physics world it was taken beside has that
    /// moment (`ropes.State.standIn`).
    pub const Moment = struct { ropes: ropes.State, clock: f32 };

    pub fn save(self: *const Kit) Moment {
        return .{ .ropes = self.ropes, .clock = self.clock };
    }

    /// Back to `moment`; the physics world has gone back already, and `whole` is
    /// what it said of it. If its memory did not come back no rope hung then, and
    /// the table of now is emptied: the moment's would lie over the links of
    /// ticks that never were.
    pub fn goBack(self: *Kit, moment: Moment, whole: bool) void {
        if (whole) self.ropes = moment.ropes else self.ropes.reset();
        self.clock = moment.clock;
    }

    /// Stop and a scene load: the world is new, so is everything here but
    /// the piece layouts (content, like the mesh cache).
    pub fn reset(self: *Kit) void {
        self.destruction.reset();
        self.ropes.reset();
        self.clock = 0;
    }

    /// A project file changed on disk: what was measured from it is read again
    /// by the next break (`Session.onAssetChanged`, in any play state).
    pub fn invalidateAsset(self: *Kit, path: []const u8) void {
        self.destruction.invalidate(path);
    }

    /// Before the frame's `sync`.
    pub fn beforeStep(self: *Kit, simulation: *PhysicsWorld, world: *World, dt: f32) void {
        _ = simulation;
        ropes.beforeSync(&self.ropes, world, dt);
    }

    /// After the frame's `writeBack`: this step's contacts.
    pub fn tick(self: *Kit, simulation: *PhysicsWorld, world: *World, dt: f32) !void {
        self.clock += dt;
        if (self.sound) |hook| {
            for (simulation.events()) |event| {
                const request = impact_audio.decide(world, event, self.clock) orelse continue;
                hook.call(hook.ctx, request);
            }
        }
        destruction.tick(&self.destruction, simulation, world, simulation.projectRoot());
    }

    /// Shatter a `Breakable` now, whatever hit it (the `break_now` op).
    /// With no simulation (a stopped scene) the pieces are laid down at
    /// rest for the next Play to build; `root` is the project folder the
    /// pieces file lives under.
    pub fn breakNow(self: *Kit, simulation: ?*PhysicsWorld, world: *World, root: []const u8, entity: Entity) destruction.BreakError!u32 {
        return destruction.shatter(&self.destruction, simulation, world, root, entity, 0, math.vec3_zero);
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = destruction;
    _ = ropes;
    _ = impact_audio;
}
