//! **The ground of a height map, solid** (docs/PHYSICS.md → "Height maps"): a
//! `Terrain.heightmap` as one Jolt height field shape over the whole map, on one
//! static body.
//!
//! **The whole map, always.** It is in the simulation from the first step to
//! the last, at every sample: nothing about it follows a camera, a body or a
//! machine, so a peer, a replay and a rollback all stand on the same ground,
//! and a ray hits a hill three kilometres off.
//!
//! **One shape, so no seam.** Two height fields side by side meet at an edge
//! that Jolt counts as sharp from both sides, whatever the ground does there: a
//! character walking across one on level ground rose 5 mm, where it does not
//! rise a micrometre elsewhere (`height_field_tests.zig`). One shape over the
//! whole map has no such edge.
//!
//! Jolt stores samples in square blocks and walks them as a power of two of
//! blocks a side (with another count it reads blocks it never wrote). The block
//! is chosen from 4 to 7 samples so that square is as small as can be (`squareOf`):
//! 8193 samples become 2048 blocks of 5, 10240 a side, no ground past the map.
//! Each sample is 8 bits between its block's lowest and highest, so the ground
//! is within a 510th of a block's own height of the map's. Under two bytes a
//! sample of that square, where a triangle mesh keeps about forty.
//!
//! **Left open where a volume is set into it** (`terrain/opening.zig`,
//! docs/PROCGEN.md → "A volume set into a height map"): there the volume's
//! chunks are the ground. An edge with ground on one side only is a sharp edge
//! to Jolt as well, and two such edges may leave a ray between them, so neither
//! ground ends on the line they share: this one goes on for a quad inside it,
//! sinking a little under the volume's, and the volume's goes on under this one
//! as far (`procgen/chunk_join.zig`).
//!
//! The shape is built once for a map at a size (on the loader's thread, never
//! the frame's) and kept apart from the body: Stop and a moved origin make the
//! body again and reuse it.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");
const jolt_hold = @import("jolt_hold.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");

const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const Opening = opening_mod.Opening;

/// The smallest and largest block Jolt is given (it takes 2 to 8).
const smallest_block: u32 = 4;
const largest_block: u32 = 7;

/// The square Jolt is given for a map `side` samples across, and its block:
/// a power of two of blocks, the smallest square that holds the map.
pub const Square = struct { side: u32, block: u32 };

pub fn squareOf(side: u32) Square {
    var best = Square{ .side = std.math.maxInt(u32), .block = smallest_block };
    for (smallest_block..largest_block + 1) |size| {
        const block: u32 = @intCast(size);
        // Two blocks at the least: Jolt wants one level of its grid.
        const blocks = std.math.ceilPowerOfTwoAssert(u32, @max(std.math.divCeil(u32, side, block) catch unreachable, 2));
        if (blocks * block < best.side) best = .{ .side = blocks * block, .block = block };
    }
    return best;
}

/// A row of the map, for Jolt's settings to be filled with.
fn lineOf(map: *const anyopaque, row: u32, out: [*]f32) callconv(.c) void {
    const given: *const HeightMap = @ptrCast(@alignCast(map));
    given.line(row, out[0..given.side]);
}

/// One map's shape at one size. Immutable: bodies in any number of worlds
/// share it, each holding its own reference to it.
pub const HeightField = struct {
    allocator: Allocator,
    shape: *zphy.Shape,

    /// Build the shape of `map` at `scale`, every axis stretched by `stretch`
    /// (the entity's scale), left open in each of `openings`. A physics world
    /// must exist, and outlive it.
    pub fn build(allocator: Allocator, map: *const HeightMap, scale: height_map.Scale, stretch: [3]f32, openings: []const Opening) !*HeightField {
        const square = squareOf(map.side);
        const step = scale.step(map);
        const half = scale.size * 0.5;
        // Samples a step apart, the map's middle at the entity's own place. A
        // flat map still needs a height scale to divide by: its samples are
        // then nanometres, which nobody stands on.
        const offset = [3]f32{ -half * stretch[0], 0, -half * stretch[2] };
        const sizes = [3]f32{ step * stretch[0], @max(scale.unit() * stretch[1], 1.0e-9), step * stretch[2] };
        const squares = try allocator.alloc([3]u32, openings.len);
        defer allocator.free(squares);
        for (openings, squares) |opening, *given| given.* = .{ opening.column, opening.row, opening.quads };
        const sunk = opening_mod.overlap_depth * sizes[0] / sizes[1];
        // Whatever world is at work on this thread, the shape is the caller's.
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        const made = jolt_glue.JPC_ZG_HeightField_Create(map, lineOf, map.side, square.side, square.block, 8, &offset, &sizes, squares.ptr, @intCast(squares.len), sunk) orelse return error.HeightFieldFailed;
        const shape: *zphy.Shape = @ptrCast(@alignCast(made));
        errdefer shape.release();
        const self = try allocator.create(HeightField);
        self.* = .{ .allocator = allocator, .shape = shape };
        return self;
    }

    /// The bytes Jolt holds for the shape.
    pub fn bytes(self: *const HeightField) u64 {
        return jolt_glue.JPC_ZG_Shape_SizeBytes(self.shape);
    }

    pub fn destroy(self: *HeightField) void {
        // A world that can go back may keep the shape longer (`jolt_hold.zig`).
        self.shape.setUserData(jolt_hold.given_up);
        self.shape.release();
        self.allocator.destroy(self);
    }
};
