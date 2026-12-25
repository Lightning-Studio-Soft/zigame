//! The ops contract's types for `borrow_clips` (docs/RENDERING.md → "Clips from
//! another model"): the clips of one model, played by another.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// `borrow_clips`: what to change in a model's file of borrowed clips. With no
/// `from` it only answers what the model borrows.
pub const BorrowClipsRequest = struct {
    /// The model that plays them (`assets/hero.glb`).
    model: []const u8,
    /// The model they are of.
    from: []const u8 = "",
    /// JSON: `{"Walk": "walk_forward"}`, each clip by its name here and there,
    /// or a list of names it keeps. They join the ones borrowed already.
    /// Nothing: every clip `from` has, the first time.
    clips_json: []const u8 = "",
    /// JSON: a bone of `model` → the bone of `from` it follows, "" for none,
    /// null to have it found again.
    bones_json: []const u8 = "",
    /// JSON: a bone of `model` → `[x, y, z]` degrees it is turned by on top,
    /// or null for none.
    turns_json: []const u8 = "",
    /// How long its steps are beside the other's; 0 goes by the legs.
    stride: ?f32 = null,
    /// Whether feet and hands are put where they belong.
    feet: ?bool = null,
    hands: ?bool = null,
    /// Give back the clips of `clips_json`, or all that are `from`'s.
    remove: bool = false,
    /// Every clip and every bone in the answer.
    detail: bool = false,
    checkpoint: bool = true,
};

/// One borrowed clip, as this model plays it.
pub const BorrowedClip = struct {
    name: []const u8,
    /// What the other model calls it.
    from: []const u8,
    seconds: f32,
    /// The farthest a foot, and a hand that is on the ground or at the other
    /// one, is from where it belongs, metres: the limb is too short.
    feet_off: f32,
    hands_off: f32,
    /// The share of the clip a hand is held to the ground, and to the other.
    grounded: f32,
    together: f32,
};

/// Why a bone follows the one it does.
pub const FollowedBy = enum { file, name, place };

/// A bone of the model and the one it follows; `share` of the way from
/// `follows` to `next` when it lies between two.
pub const FollowedBone = struct {
    bone: []const u8,
    follows: []const u8,
    next: []const u8 = "",
    share: f32 = 1,
    why: FollowedBy,
};

/// A model that lends clips.
pub const ClipLender = struct {
    file: []const u8,
    /// Why none of its clips are here, or "".
    refused: []const u8 = "",
    /// The file names none: it is every clip of it.
    all: bool = false,
    clips: []const BorrowedClip = &.{},
    /// Clips that are to be borrowed and aren't, each with the reason.
    left_out: []const []const u8 = &.{},
    /// How long its steps are beside the other's, and whether the
    /// file says so.
    stride: f32 = 1,
    stride_said: bool = false,
    feet: bool = true,
    hands: bool = true,
    /// Which bone follows which (with `detail`; `bone_count` always).
    bones: []const FollowedBone = &.{},
    bone_count: u32 = 0,
    /// The first bone of each limb that follows nothing.
    idle: []const []const u8 = &.{},
};

/// What `borrow_clips` answers. A refusal (no such model, a clip that isn't
/// there) is an ANSWER with `ok = false` and the reason in `refused`, never an
/// error, and changes nothing.
pub const BorrowClipsReport = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    /// `assets/hero.glb`, and its `assets/hero.glb.clips.json`, whether that is
    /// there or not.
    model: []const u8 = "",
    file: []const u8 = "",
    /// The file changed (or went, when nothing is borrowed any more).
    written: bool = false,
    /// How long the longest of its legs is, metres: what `feet_off` is beside.
    leg: f32 = 0,
    lenders: []const ClipLender = &.{},

    /// Free the report and every string in it.
    pub fn deinit(self: *BorrowClipsReport) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn borrowClipsUnsupported(_: *anyopaque, _: std.mem.Allocator, _: BorrowClipsRequest) api.Error!BorrowClipsReport {
    return error.NotSupported;
}
