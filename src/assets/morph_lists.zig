//! **A part's shapes, point by point**, as the graphics card reads them
//! (`gpu/morph_pass.zig`, docs/RENDERING.md → "Animation" → "Morph targets"): for
//! each vertex the shapes that move it, in the order of their numbers, and how
//! far. The card moves many vertices at once, and each needs its own shapes; the
//! processor goes shape by shape (`MorphTarget`).
//!
//! Which way a part goes is settled here, by how much its shapes move, when the
//! model is loaded: `wanted`. They are made beside the frame, with the rest of
//! the model.
const std = @import("std");
const gltf = @import("gltf.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Allocator = std.mem.Allocator;

/// How many moves of single points the shapes of a part hold together before it
/// goes to the card. Fewer are done sooner than a dispatch is recorded.
pub const enough: usize = 8192;

/// The most that one storage buffer binding holds on any device (WebGPU's
/// default).
pub const max_binding: usize = 128 << 20;
/// The most vertices one dispatch covers, 64 to a group.
pub const max_vertices: usize = 65535 * 64;

/// Numbers of one move with a normal's turn, and without.
const turning = 6;
const moving = 3;

/// Why a part with enough to move stays with the processor.
pub const TooLarge = struct { bytes: usize, vertices: usize };

/// What becomes of a part: the processor moves it, the card does, or the card
/// would if one of its buffers held as much.
pub const Way = union(enum) { processor, card, too_large: TooLarge };

/// How many moves of single points the shapes of `morph` hold.
pub fn movesOf(morph: *const gltf.Morph) usize {
    var sum: usize = 0;
    for (morph.targets) |*target| sum += target.positions.len;
    return sum;
}

fn turns(morph: *const gltf.Morph) bool {
    for (morph.targets) |*target| if (target.normals != null) return true;
    return false;
}

pub fn wayOf(primitive: *const gltf.Primitive) Way {
    const morph = if (primitive.morph) |*has| has else return .processor;
    const moves = movesOf(morph);
    if (moves < enough) return .processor;
    const vertices = primitive.mesh.vertices.len;
    const largest = @max(moves *| (if (turns(morph)) @as(usize, turning) else moving) *| 4, vertices *| @sizeOf(Vertex));
    if (largest > max_binding or vertices > max_vertices) return .{ .too_large = .{ .bytes = largest, .vertices = vertices } };
    return .card;
}

pub const Lists = struct {
    /// The moves of vertex `v` are `first[v]` to `first[v + 1]`.
    first: []u32,
    /// Which shape each move is of, two to a word.
    shapes: []u32,
    /// How far it goes, and how the normal turns if `turns`.
    moves: []f32,
    turns: bool,

    pub fn deinit(self: *Lists, allocator: Allocator) void {
        allocator.free(self.first);
        allocator.free(self.shapes);
        allocator.free(self.moves);
        self.* = undefined;
    }

    /// The lists of `morph`, on a mesh of `vertices`.
    pub fn of(allocator: Allocator, morph: *const gltf.Morph, vertices: usize) error{OutOfMemory}!Lists {
        const with_turns = turns(morph);
        const stride: usize = if (with_turns) turning else moving;
        const count = movesOf(morph);
        const first = try allocator.alloc(u32, vertices + 1);
        errdefer allocator.free(first);
        @memset(first, 0);
        for (morph.targets) |*target| for (0..target.positions.len) |entry| {
            first[target.vertexOf(entry) + 1] += 1;
        };
        for (first[1..], first[0..vertices]) |*next, before| next.* += before;
        const shapes = try allocator.alloc(u32, (count + 1) / 2);
        errdefer allocator.free(shapes);
        @memset(shapes, 0);
        const moves = try allocator.alloc(f32, count * stride);
        errdefer allocator.free(moves);
        const next = try allocator.dupe(u32, first[0..vertices]);
        defer allocator.free(next);
        for (morph.targets, 0..) |*target, shape| for (target.positions, 0..) |position, entry| {
            const vertex = target.vertexOf(entry);
            const at = next[vertex];
            next[vertex] += 1;
            shapes[at / 2] |= @as(u32, @intCast(shape)) << @intCast(16 * (at % 2));
            const move = moves[at * stride ..][0..stride];
            move[0..3].* = position;
            if (with_turns) move[3..6].* = if (target.normals) |normals| normals[entry] else @splat(0);
        };
        return .{ .first = first, .shapes = shapes, .moves = moves, .turns = with_turns };
    }
};

comptime {
    // Two shape numbers go into a word.
    std.debug.assert(gltf.max_morph_targets <= 1 << 16);
}

test {
    _ = @import("morph_lists_tests.zig");
}
