//! The ops contract's types for `pose_bones` (docs/RENDERING.md → "Bones turned
//! by hand"): a skinned character's bones turned by hand, a limb that goes from
//! IK to them or back, and the pose it stands in kept as a file.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// Which way a limb of `LimbIk` goes on, from how it is drawn.
pub const LimbTo = enum {
    /// Its bones turned by hand.
    fk,
    /// Its end held where it is.
    ik,
};

/// `pose_bones`: what to change, all of it optional. With nothing it only
/// answers how the character stands.
pub const PoseBonesRequest = struct {
    /// The character: the entity with its skinned model, or the one above it.
    entity: api.Entity,
    /// A JSON object, bone → `[x, y, z]` degrees, or `{"turn", "move", "mode",
    /// "weight"}` (what is left out stays as it is), or null to let it go.
    bones_json: []const u8 = "",
    /// Every bone that is turned by hand lets go, before `bones_json`.
    release_all: bool = false,
    /// Seconds each change takes to show, while the game runs. Null: at once,
    /// and a limb handed over takes its own `fade`.
    ease: ?f32 = null,
    /// A limb of its `LimbIk`, by its name, its end bone or its number from 1,
    /// that goes on `to`.
    limb: []const u8 = "",
    to: LimbTo = .fk,
    /// Keep the pose it stands in, once all that is done, under this name in
    /// `<model>.poses.json`.
    save_as: []const u8 = "",
    /// Every bone in the answer, not only those its body has a part for.
    detail: bool = false,
    checkpoint: bool = true,
};

/// A bone turned by hand.
pub const TurnedBone = struct {
    bone: []const u8,
    /// It comes on top of the clip's turn; else it takes its place.
    adds: bool,
    /// Degrees about the model's axes, and metres along them.
    turn: [3]f32,
    move: [3]f32,
    weight: f32,
    /// Seconds until it is there.
    left: f32,
    /// Let go: the clips have the bone back once `left` has run out.
    leaves: bool,
};

/// How a bone stands as it is drawn.
pub const StandingBone = struct {
    bone: []const u8,
    /// Degrees about the model's axes from how it stands at rest, and metres.
    turn: [3]f32,
    move: [3]f32,
    /// How far past what its joint in the model's body allows, degrees (0:
    /// within it, or no part of the body hangs on it).
    past: f32,
};

/// What `pose_bones` answers. A refusal (no such bone, no model that is
/// skinned) is an ANSWER with `ok = false` and the reason in `refused`, never
/// an error, and changes nothing.
pub const PoseBonesReport = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    /// The entity with the skinned model.
    entity: api.Entity = 0,
    name: []const u8 = "",
    /// `assets/hero.glb`, and its `assets/hero.glb.poses.json`, whether that is
    /// there or not.
    model: []const u8 = "",
    file: []const u8 = "",
    /// The names of the poses kept in it.
    poses: []const []const u8 = &.{},
    /// This call kept one.
    saved: bool = false,
    turned: []const TurnedBone = &.{},
    bones: []const StandingBone = &.{},
    /// How many the model has; `bones` leaves some out without `detail`.
    bone_count: u32 = 0,
    /// Something in the scene changed.
    changed: bool = false,

    /// Free the report and every string in it.
    pub fn deinit(self: *PoseBonesReport) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn poseBonesUnsupported(_: *anyopaque, _: std.mem.Allocator, _: PoseBonesRequest) api.Error!PoseBonesReport {
    return error.NotSupported;
}
