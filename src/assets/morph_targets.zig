//! **A model's shapes** (morph targets, blend shapes) as the loader keeps them
//! (docs/RENDERING.md → "Animation" → "Morph targets"): how far each one moves
//! which points, what a mesh wears when nothing else says so, and every name in
//! the model once.
//!
//! A shape of a face moves a part of its points, and one of a whole body none of
//! most of its parts. So a shape keeps the points it moves alone where that is
//! smaller, and nothing at all where it moves none.
//!
//! A model has as many shapes as its file has. The limits here are for a file
//! that was made to do harm.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Most shapes one part of a model has: several times what the largest faces
/// carry.
pub const max_targets: usize = 4096;

/// Most points all shapes of a model are looked for in, each shape counted with
/// every point of its mesh: a small file can name one long list of nothing from
/// thousands of shapes. Asked before one of them is read.
pub const max_read: usize = 1 << 29;

/// Most points all shapes of a model move together: a small file can name one
/// list of points from thousands of shapes. Asked before the next is kept.
pub const max_moved: usize = 1 << 26;

/// A mesh with fewer points than this keeps every shape whole: there is
/// nothing to save.
const small_mesh: usize = 64;

/// One morph target: how far each point it moves goes (and how its normal
/// turns) at weight 1.
pub const MorphTarget = struct {
    /// The vertices of the mesh it moves, ascending, as many as there are
    /// `positions`; null when it lists every one in order, the flat-normal
    /// unweld included. Empty for a shape that moves nothing in this part.
    vertices: ?[]const u32 = null,
    positions: []const [3]f32,
    /// Null when the file gives none, or when the primitive's normals are
    /// computed per face (no NORMAL attribute): those follow no delta.
    normals: ?[]const [3]f32 = null,

    /// A shape that moves nothing.
    pub const still: MorphTarget = .{ .vertices = &.{}, .positions = &.{} };

    /// Whether wearing it moves nothing.
    pub fn isStill(self: *const MorphTarget) bool {
        return self.positions.len == 0;
    }

    /// The vertex its `entry`th move is of.
    pub fn vertexOf(self: *const MorphTarget, entry: usize) u32 {
        return if (self.vertices) |listed| listed[entry] else @intCast(entry);
    }

    /// How far it moves `vertex`: nothing for one it does not list.
    pub fn moveOf(self: *const MorphTarget, vertex: u32) [3]f32 {
        const listed = self.vertices orelse return self.positions[vertex];
        const entry = std.sort.binarySearch(u32, listed, vertex, orderU32) orelse return @splat(0);
        return self.positions[entry];
    }

    fn orderU32(wanted: u32, listed: u32) std.math.Order {
        return std.math.order(wanted, listed);
    }
};

/// A primitive's morph targets and the mesh's default weights.
pub const Morph = struct {
    targets: []const MorphTarget,
    /// `mesh.weights` from the file, one for each target; empty when all are 0.
    default_weights: []const f32 = &.{},
    /// The targets' names, from the mesh's `extras.targetNames` (the
    /// de-facto convention Blender and three.js write; glTF itself names
    /// none): target `i` is `target_names[i]`. Empty when the file names
    /// none, never longer than `targets`. What `Morph.named` looks up.
    target_names: []const []const u8 = &.{},
    /// For each of `target_names`, which of the model's names it is
    /// (`Names.list`); `unnamed` for none, and for a name an earlier target of
    /// this part has already.
    shapes: []const u32 = &.{},

    /// The index of the target named `name`, if the file names one so.
    pub fn indexOf(self: *const Morph, name: []const u8) ?usize {
        for (self.target_names, 0..) |target_name, index| {
            if (std.mem.eql(u8, target_name, name)) return index;
        }
        return null;
    }

    /// The weight the file gives target `index`.
    pub fn defaultWeight(self: *const Morph, index: usize) f32 {
        return if (index < self.default_weights.len) self.default_weights[index] else 0;
    }
};

/// What `Morph.shapes` says of a target that no name reaches.
pub const unnamed: u32 = std.math.maxInt(u32);

/// Every name a model's shapes have, once, in byte order.
pub const Names = struct {
    list: []const []const u8 = &.{},

    /// Which of the names `name` is.
    pub fn find(self: *const Names, name: []const u8) ?u32 {
        const index = std.sort.binarySearch([]const u8, self.list, name, orderNames) orelse return null;
        return @intCast(index);
    }

    fn orderNames(wanted: []const u8, listed: []const u8) std.math.Order {
        return std.mem.order(u8, wanted, listed);
    }

    /// The names of `morphs`, and in each of them which of those its targets
    /// are. Everything lives in `arena`.
    pub fn of(arena: Allocator, scratch: Allocator, morphs: []const *Morph) error{OutOfMemory}!Names {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(scratch);
        // A mesh that a hundred nodes place is one list of names.
        var done: std.AutoHashMapUnmanaged([*]const []const u8, []const u32) = .empty;
        defer done.deinit(scratch);
        for (morphs) |morph| {
            if (morph.target_names.len == 0) continue;
            const entry = try done.getOrPut(scratch, morph.target_names.ptr);
            if (entry.found_existing) continue;
            entry.value_ptr.* = &.{};
            for (morph.target_names) |name| if (name.len > 0) try all.append(scratch, name);
        }
        if (all.items.len == 0) return .{};
        std.mem.sort([]const u8, all.items, {}, isBefore);
        var kept: usize = 1;
        for (all.items[1..]) |name| {
            if (std.mem.eql(u8, name, all.items[kept - 1])) continue;
            all.items[kept] = name;
            kept += 1;
        }
        const names = Names{ .list = try arena.dupe([]const u8, all.items[0..kept]) };
        // Which target of the part at hand has a name first.
        const taken = try scratch.alloc(usize, kept);
        defer scratch.free(taken);
        @memset(taken, 0);
        var turn: usize = 0;
        for (morphs) |morph| {
            if (morph.target_names.len == 0) continue;
            const entry = done.getPtr(morph.target_names.ptr).?;
            if (entry.len == 0) {
                turn += 1;
                const shapes = try arena.alloc(u32, morph.target_names.len);
                for (shapes, morph.target_names) |*shape, name| {
                    shape.* = unnamed;
                    const index = names.find(name) orelse continue;
                    if (taken[index] == turn) continue;
                    taken[index] = turn;
                    shape.* = index;
                }
                entry.* = shapes;
            }
            morph.shapes = entry.*;
        }
        return names;
    }

    fn isBefore(_: void, first: []const u8, second: []const u8) bool {
        return std.mem.order(u8, first, second) == .lt;
    }
};

/// Room to look a shape over in before it is kept, used again for each one.
pub const Packer = struct {
    scratch: Allocator,
    vertices: std.ArrayList(u32) = .empty,
    positions: std.ArrayList([3]f32) = .empty,
    normals: std.ArrayList([3]f32) = .empty,

    pub fn deinit(self: *Packer) void {
        self.vertices.deinit(self.scratch);
        self.positions.deinit(self.scratch);
        self.normals.deinit(self.scratch);
    }

    /// The shape that `source` describes over `count` points, in `arena`:
    /// `position(vertex)` is where it moves one, `normal(vertex)` how it turns
    /// it, null when it turns none.
    pub fn pack(self: *Packer, arena: Allocator, count: usize, source: anytype) error{OutOfMemory}!MorphTarget {
        self.vertices.clearRetainingCapacity();
        self.positions.clearRetainingCapacity();
        self.normals.clearRetainingCapacity();
        const turns = count > 0 and source.normal(0) != null;
        for (0..count) |vertex| {
            const position = source.position(vertex);
            const normal: [3]f32 = if (turns) source.normal(vertex).? else @splat(0);
            if (isNothing(position) and isNothing(normal)) continue;
            try self.vertices.append(self.scratch, @intCast(vertex));
            try self.positions.append(self.scratch, position);
            if (turns) try self.normals.append(self.scratch, normal);
        }
        const moved = self.vertices.items.len;
        if (moved == 0) return .still;
        const each: usize = if (turns) 24 else 12;
        if (count >= small_mesh and moved * (each + @sizeOf(u32)) < count * each) return .{
            .vertices = try arena.dupe(u32, self.vertices.items),
            .positions = try arena.dupe([3]f32, self.positions.items),
            .normals = if (turns) try arena.dupe([3]f32, self.normals.items) else null,
        };
        return .{
            .positions = try self.spread(arena, count, self.positions.items),
            .normals = if (turns) try self.spread(arena, count, self.normals.items) else null,
        };
    }

    fn spread(self: *const Packer, arena: Allocator, count: usize, moves: []const [3]f32) error{OutOfMemory}![]const [3]f32 {
        if (moves.len == count) return arena.dupe([3]f32, moves);
        const out = try arena.alloc([3]f32, count);
        @memset(out, @splat(0));
        for (self.vertices.items, moves) |vertex, move| out[vertex] = move;
        return out;
    }
};

fn isNothing(move: [3]f32) bool {
    return move[0] == 0 and move[1] == 0 and move[2] == 0;
}

test {
    _ = @import("morph_targets_tests.zig");
}
