//! The request and the answer of `list_copies` and `edit_copies` (`ops/copies_ops.zig`): the copies of a `ModelScatter`,
//! which are rows of its `.places` file.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;
const freeArena = api.freeArena;

/// One copy, in the level: metres, degrees about x, y and z, and how many times its own size it is.
pub const Copy = struct {
    /// Its row in the file, from 0. Another once one before it is taken out.
    index: u32 = 0,
    position: [3]f32,
    rotation: [3]f32 = .{ 0, 0, 0 },
    scale: [3]f32 = .{ 1, 1, 1 },
};

/// A ball in the level.
pub const Around = struct {
    center: [3]f32,
    radius: f32 = 1,
};

pub const CopiesRequest = struct {
    /// How far from a point the copy that "stands there" may have its own, in metres.
    pub const reach: f32 = 2;

    /// Who has the `ModelScatter`.
    entity: Entity,
    /// Taken out before any is put in: every copy that stands in there, or just the one nearest to the middle.
    remove: ?Around = null,
    nearest_only: bool = false,
    place: []const Copy = &.{},
    /// Each `position` is a point on the ground, and the model stands on it.
    standing: bool = false,
    /// How many to tell of, the nearest to `around` first, or in the order of the file.
    most_listed: u32 = 0,
    around: ?Around = null,
    /// One `edit:` checkpoint after a change (the CLI and the tests turn it off).
    checkpoint: bool = true,
};

/// Free with `deinit`.
pub const Copies = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was changed or told, or empty.
    refused: []const u8 = "",
    /// The `.places` file, and whether it is a new one.
    file: []const u8 = "",
    is_new: bool = false,
    /// How many the file holds now.
    total: u32 = 0,
    placed: u32 = 0,
    removed: u32 = 0,
    /// How many there are to tell of, `rows` being the first of them.
    found: u32 = 0,
    rows: []const Copy = &.{},
    /// The checkpoint's commit, or empty.
    commit: []const u8 = "",

    pub fn deinit(self: Copies) void {
        freeArena(self.arena);
    }
};
