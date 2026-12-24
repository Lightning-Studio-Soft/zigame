//! **What the physics keeps** (docs/TESTING.md → "What holds the memory?"): of
//! every model a body is shaped from, its triangles and what the engine
//! underneath made of them, and that engine's own count of all it holds.
const std = @import("std");
const box2d = @import("box2d");
const asset_path = @import("../assets/asset_path.zig");
const jolt_glue = @import("jolt_glue.zig");
const jolt_world = @import("jolt_world.zig");
const world_mod = @import("world.zig");

const Allocator = std.mem.Allocator;

/// The shapes made from one file, whatever part of it each is.
pub const HeldShape = struct {
    file: []const u8,
    triangles: u64 = 0,
    /// Its triangles as they were read, in the session's own memory.
    read_bytes: u64 = 0,
    /// What the engine underneath made of them, part of `heapBytes`.
    made_bytes: u64 = 0,
};

/// By file, in no order. Everything is `arena`'s.
pub fn collect(arena: Allocator, world: *const world_mod.PhysicsWorld) error{OutOfMemory}![]const HeldShape {
    if (!world_mod.has_jolt) return &.{};
    const backend = switch (world.backend) {
        .three_d => |backend| backend,
        .two_d => return &.{},
    };
    var rows: std.StringArrayHashMapUnmanaged(HeldShape) = .empty;
    var read = backend.meshes.entries.iterator();
    while (read.next()) |entry| {
        const row = try rowOf(arena, &rows, entry.key_ptr.*);
        const geometry = entry.value_ptr;
        row.triangles += geometry.indices.len / 3;
        row.read_bytes += std.mem.sliceAsBytes(geometry.positions).len + std.mem.sliceAsBytes(geometry.indices).len;
    }
    var built = backend.built_shapes.entries.iterator();
    while (built.next()) |entry| {
        // Made once: this is the one it keeps, held once more.
        const shape = entry.value_ptr.*.createShape() catch continue;
        defer shape.release();
        const row = try rowOf(arena, &rows, entry.key_ptr.*[2..]);
        row.made_bytes += jolt_glue.JPC_ZG_Shape_SizeBytes(shape);
    }
    return rows.values();
}

fn rowOf(arena: Allocator, rows: *std.StringArrayHashMapUnmanaged(HeldShape), spec: []const u8) error{OutOfMemory}!*HeldShape {
    const file = asset_path.parseRef(spec).path;
    const slot = try rows.getOrPut(arena, file);
    if (!slot.found_existing) {
        slot.key_ptr.* = try arena.dupe(u8, file);
        slot.value_ptr.* = .{ .file = slot.key_ptr.* };
    }
    return slot.value_ptr;
}

/// What the engines underneath hold now for every world of this process: the
/// bodies, their shapes and contacts. Null: this build does not count it.
pub fn heapBytes() ?u64 {
    const flat: u64 = @intCast(@max(box2d.b2GetByteCount(), 0));
    if (!world_mod.has_jolt) return flat;
    return flat + (jolt_world.heapBytes() orelse return null);
}

test {
    _ = @import("held_shapes_tests.zig");
}
