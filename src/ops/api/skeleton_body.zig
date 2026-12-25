//! The ops contract's types for `make_body` and `get_body` (docs/PHYSICS.md →
//! "A body from a skeleton"): the physics body of a skinned model, fitted to it
//! and saved beside it, and what it is.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// `make_body`: fit a body to a model's skeleton and save it beside the model.
pub const MakeBodyRequest = struct {
    /// `assets/hero.glb`.
    model: []const u8,
    /// Kilograms of the whole body; 0 weighs it by its size.
    mass: f32 = 0,
    /// Write over a body that is there already.
    replace: bool = false,
    checkpoint: bool = true,
};

/// `get_body`: the body saved beside a model.
pub const GetBodyRequest = struct {
    /// `assets/hero.glb`, or its body file.
    model: []const u8,
};

/// One rigid part, as it stands on the model.
pub const BodyPart = struct {
    /// The bone it moves, with every bone under it that has no part.
    bone: []const u8,
    /// The part its joint holds it to; "" for the first.
    above: []const u8,
    /// `capsule`, `box` or `sphere`.
    shape: []const u8,
    /// Metres: across the joint's axis, along the part, and through it.
    size: [3]f32,
    mass: f32,
    /// How many bones go with it, its own too.
    bones: u32,
    /// Degrees from the rest pose: about the joint's axis, sideways, and along
    /// the part.
    bend: [2]f32,
    side: [2]f32,
    twist: [2]f32,
};

/// Something wrong in the file, in words.
pub const BodyProblem = struct {
    /// Its line in the file, from 1.
    line: ?u32,
    /// The row does nothing as it is written.
    is_error: bool,
    text: []const u8,
};

/// What a body is. A refusal (no such model, no skeleton in it, no body yet, a
/// body there already) is an ANSWER with `ok = false` and the reason in
/// `refused`, never an error.
pub const BodyReport = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    /// `assets/hero.glb`.
    model: []const u8 = "",
    /// `assets/hero.glb.body.json`, whether it is there or not.
    file: []const u8 = "",
    /// This call wrote it.
    written: bool = false,
    /// What was made of the skeleton: "2 legs, 2 arms, a head".
    skeleton: []const u8 = "",
    /// Kilograms of all the parts, and the model's height at rest in metres.
    mass: f32 = 0,
    height: f32 = 0,
    /// Each after the one it hangs from.
    parts: []const BodyPart = &.{},
    /// Pairs of parts told to pass through each other.
    ignored: u32 = 0,
    /// Limbs without a part: they go stiff with what they hang from.
    stiff_limbs: u32 = 0,
    problems: []const BodyProblem = &.{},

    /// Free the answer (its arena).
    pub fn deinit(self: *BodyReport) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's defaults: an implementation without the ops (the MCP stub)
/// answers `NotSupported`.
pub fn makeBodyUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeBodyRequest) api.Error!BodyReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

pub fn getBodyUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: GetBodyRequest) api.Error!BodyReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
