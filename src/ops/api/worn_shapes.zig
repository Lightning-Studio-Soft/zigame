//! The ops contract's types for `blend_shapes` (docs/RENDERING.md → "Animation" →
//! "Morph targets"): the shapes of a character's model by name, and those it wears.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every
//! public name here: callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// `blend_shapes`: what to wear, all of it optional. With nothing it only answers
/// which shapes there are and what is worn.
pub const BlendShapesRequest = struct {
    /// The entity that draws the model, or one above it.
    entity: api.Entity,
    /// A JSON object, shape → how much of it is worn; 0 or null takes it off. A
    /// shape without a name goes by its number, counted from 0.
    shapes_json: []const u8 = "",
    /// Nothing it wears by hand but these.
    only: bool = false,
    /// These are all it wears, whatever clips and the file say; null leaves that as
    /// it is.
    replace: ?bool = null,
    /// Names with this in them alone.
    filter: []const u8 = "",
    /// Every name in the answer, however many there are.
    detail: bool = false,
};

/// A shape and how much of it is worn by hand.
pub const ShapeWorn = struct {
    shape: []const u8,
    weight: f32,
    /// A part of the model has it.
    known: bool,
};

/// What `blend_shapes` answers. A refusal (no such shape, no model that has any) is
/// an ANSWER with `ok = false` and the reason in `refused`, never an error, and
/// changes nothing.
pub const BlendShapesReport = struct {
    arena: *std.heap.ArenaAllocator,
    ok: bool = false,
    refused: []const u8 = "",
    /// The entity that draws the model.
    entity: api.Entity = 0,
    name: []const u8 = "",
    model: []const u8 = "",
    /// The names the request asked for, in the order of their letters, and how many
    /// the model has in all.
    shapes: []const []const u8 = &.{},
    shape_count: u32 = 0,
    /// The most shapes one part of the model has, with a name or without.
    most_in_part: u32 = 0,
    worn: []const ShapeWorn = &.{},
    replace: bool = false,
    /// Clips, the file and a `Morph` reach the first 64 shapes of a part alone: the
    /// project is made with zigame 1.0 and the model has more.
    held_back: bool = false,
    /// Something in the scene changed.
    changed: bool = false,

    /// Free the report and every string in it.
    pub fn deinit(self: *BlendShapesReport) void {
        freeArena(self.arena);
        self.* = undefined;
    }
};

/// The vtable's default: an implementation without the op (the MCP stub) answers
/// `NotSupported`.
pub fn blendShapesUnsupported(_: *anyopaque, _: std.mem.Allocator, _: BlendShapesRequest) api.Error!BlendShapesReport {
    return error.NotSupported;
}
