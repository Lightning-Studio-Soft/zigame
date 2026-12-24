//! The ops contract's types for `ragdoll_stats` (docs/PHYSICS.md → "A character
//! that falls"): every character of the open scene that can go limp, and how
//! each one lies.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

/// One `Ragdoll`.
pub const RagdollStat = struct {
    /// The entity with the `Ragdoll`, which draws the model.
    entity: api.Entity,
    name: []const u8,
    /// What carries it, its capsule: itself when nothing does.
    carrier: api.Entity,
    carrier_name: []const u8,
    /// `animated`, `limp` or `getting_up`, and seconds in it; once it lies
    /// still, the seconds until it did.
    state: []const u8,
    time: f32,
    /// The side it lies on: `back`, `front`, `left`, `right`.
    side: []const u8,
    settled: bool,
    /// It should be on its way up, and there is no room to stand.
    no_room: bool = false,
    /// Its pelvis in the world, while it is not animated.
    position: ?[3]f32,
    /// `assets/hero.glb`, and the body it falls with: a file, or "" for one
    /// fitted to the skeleton.
    model: []const u8,
    body: []const u8,
    parts: u32,
    /// Kilograms, at the size it stands in the scene.
    mass: f32,
    /// How it gets up: `back GetUpBack, front GetUpFront`; "" without a clip.
    clips: []const u8,
    /// Why it can't fall, in words; "" when it can.
    problem: []const u8,
};

/// `ragdoll_stats`: every character that can fall, in entity order. Free with
/// `deinit`.
pub const RagdollStats = struct {
    arena: *std.heap.ArenaAllocator,
    playing: bool,
    /// Parts in the simulation now, and how many of them move.
    bodies: u32,
    awake: u32,
    ragdolls: []const RagdollStat,

    /// Free the answer (its arena).
    pub fn deinit(self: *RagdollStats) void {
        api.freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn ragdollStatsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!RagdollStats {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}
