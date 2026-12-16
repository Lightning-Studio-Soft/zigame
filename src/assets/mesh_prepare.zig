//! **A loaded model made ready for the GPU** (docs/ASSETS.md → "Made ready for
//! the GPU"), without changing what it looks like: vertices the file holds
//! twice are kept once, and triangles and vertices go in the order
//! `mesh_order.zig` gives them. Everything a vertex carries (its skin, colour
//! and morph targets) moves with it.
//!
//! Only the renderer's copy is arranged (`decode.decodeModel`). Physics, the
//! importer and the animation clips read the file's own order.
//!
//! A mesh keeps the order of its triangles when its picture depends on it (its
//! material blends, or two of its triangles lie on the same three points), and
//! when another order would shade as many vertices.
const std = @import("std");
const gltf = @import("gltf.zig");
const mesh_order = @import("mesh_order.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Allocator = std.mem.Allocator;

/// A new order is taken when it shades at most this many vertices for each
/// hundred the file's own does.
const worth_it = 97;

/// What arranging did, summed over a model's meshes.
pub const Arranged = struct {
    /// Meshes arranged, one that several nodes place counted once.
    meshes: usize = 0,
    /// Of them, how many kept the order of their triangles.
    order_kept: usize = 0,
    vertices_before: usize = 0,
    vertices_after: usize = 0,
    before: mesh_order.Reuse = .{},
    after: mesh_order.Reuse = .{},
};

/// Arrange every mesh of `model`, in its own memory. `scratch` is given back
/// before this returns. After an error the model is only good for `deinit`.
pub fn arrange(scratch: Allocator, model: *gltf.Model) error{OutOfMemory}!Arranged {
    var sum: Arranged = .{};
    // A mesh two nodes place is one array in memory: arranged once.
    var done: std.AutoHashMapUnmanaged([*]const Vertex, usize) = .empty;
    defer done.deinit(scratch);
    for (model.primitives, 0..) |*primitive, index| {
        if (!canArrange(primitive)) continue;
        const entry = try done.getOrPut(scratch, primitive.mesh.vertices.ptr);
        if (entry.found_existing) {
            wearStreams(primitive, &model.primitives[entry.value_ptr.*]);
            continue;
        }
        entry.value_ptr.* = index;
        try arrangeOne(scratch, primitive, blends(model, primitive), &sum);
    }
    return sum;
}

/// Whether `primitive` can be seen through, as the file leaves it or in one
/// of its variants.
pub fn blends(model: *const gltf.Model, primitive: *const gltf.Primitive) bool {
    if (seenThrough(model, primitive.material)) return true;
    for (primitive.variants) |look| if (look) |wear| if (seenThrough(model, wear.material)) return true;
    return false;
}

fn seenThrough(model: *const gltf.Model, material: ?u32) bool {
    return model.materials[material orelse return false].base_color[3] < 1;
}

fn canArrange(primitive: *const gltf.Primitive) bool {
    const mesh = &primitive.mesh;
    if (mesh.vertices.len < 3 or mesh.indices.len < 3 or mesh.indices.len % 3 != 0) return false;
    for (mesh.indices) |index| if (index >= mesh.vertices.len) return false;
    return true;
}

/// The same mesh placed again: the streams `first` ended up with.
fn wearStreams(primitive: *gltf.Primitive, first: *const gltf.Primitive) void {
    primitive.mesh = first.mesh;
    primitive.skin_vertices = first.skin_vertices;
    primitive.colors = first.colors;
    primitive.uvs1 = first.uvs1;
    if (primitive.morph) |*morph| morph.targets = first.morph.?.targets;
}

fn arrangeOne(scratch: Allocator, primitive: *gltf.Primitive, keep_order: bool, sum: *Arranged) error{OutOfMemory}!void {
    const vertex_count = primitive.mesh.vertices.len;
    // The loader's arena made these for this model alone.
    const indices = @constCast(primitive.mesh.indices);
    const before = try mesh_order.measure(scratch, indices, vertex_count);

    var streams: std.ArrayList(mesh_order.Stream) = .empty;
    defer streams.deinit(scratch);
    try eachStream(primitive, scratch, &streams, appendStream);
    const kept = try scratch.alloc(u32, vertex_count);
    defer scratch.free(kept);
    const order = try scratch.dupe(u32, indices);
    defer scratch.free(order);
    const count = try mesh_order.weld(scratch, order, streams.items, kept);
    const welded = try scratch.alloc(Vertex, count);
    defer scratch.free(welded);
    for (welded, kept[0..count]) |*vertex, old| vertex.* = primitive.mesh.vertices[old];

    var as_is = keep_order or try mesh_order.hasCoincidentTriangles(scratch, order, welded);
    if (!as_is) {
        const arranged = try scratch.dupe(u32, order);
        defer scratch.free(arranged);
        try mesh_order.cacheOrder(scratch, arranged, count);
        const reuse = try mesh_order.measure(scratch, arranged, count);
        // Nothing to win (a model of boxes, a file already arranged): the
        // file's order is as good.
        as_is = reuse.shaded * 100 > (try mesh_order.measure(scratch, order, count)).shaded * worth_it;
        if (!as_is) @memcpy(order, arranged);
    }
    const moved = try mesh_order.fetchOrder(scratch, order, count);
    defer scratch.free(moved);
    const from = try scratch.alloc(u32, count);
    defer scratch.free(from);
    for (moved, kept[0..count]) |new, old| from[new] = old;
    const after = try mesh_order.measure(scratch, order, count);

    var longest: usize = 0;
    for (streams.items) |stream| longest = @max(longest, stream.stride * count);
    const room = try scratch.alloc(u8, longest);
    defer scratch.free(room);
    for (streams.items) |stream| {
        for (from, 0..) |old, new| @memcpy(room[new * stream.stride ..][0..stream.stride], stream.bytes[old * stream.stride ..][0..stream.stride]);
        @memcpy(@constCast(stream.bytes[0 .. count * stream.stride]), room[0 .. count * stream.stride]);
    }
    @memcpy(indices, order);
    shorten(primitive, count);

    sum.meshes += 1;
    sum.order_kept += @intFromBool(as_is);
    sum.vertices_before += vertex_count;
    sum.vertices_after += count;
    inline for (.{ .{ &sum.before, before }, .{ &sum.after, after } }) |pair| {
        pair[0].triangles += pair[1].triangles;
        pair[0].shaded += pair[1].shaded;
        pair[0].used += pair[1].used;
    }
}

fn appendStream(allocator: Allocator, streams: *std.ArrayList(mesh_order.Stream), comptime T: type, items: []const T) error{OutOfMemory}!void {
    // A hole between two fields would compare and hash as noise.
    comptime std.debug.assert(fieldBytes(T) == @sizeOf(T));
    try streams.append(allocator, .of(T, items));
}

fn fieldBytes(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .@"struct" => blk: {
            var sum: usize = 0;
            for (std.meta.fieldNames(T)) |name| sum += fieldBytes(@FieldType(T, name));
            break :blk sum;
        },
        .array => |array| array.len * fieldBytes(array.child),
        else => @sizeOf(T),
    };
}

/// Every array `primitive` has one entry per vertex of. A new one is added
/// here and in `shorten`, or its vertices stop matching (`mesh_prepare_tests`
/// counts the primitive's fields).
fn eachStream(primitive: *const gltf.Primitive, allocator: Allocator, streams: *std.ArrayList(mesh_order.Stream), comptime add: anytype) error{OutOfMemory}!void {
    try add(allocator, streams, Vertex, primitive.mesh.vertices);
    if (primitive.skin_vertices) |items| try add(allocator, streams, gltf.SkinVertex, items);
    if (primitive.colors) |items| try add(allocator, streams, [4]u8, items);
    if (primitive.uvs1) |items| try add(allocator, streams, [2]f32, items);
    if (primitive.morph) |morph| for (morph.targets) |target| {
        try add(allocator, streams, [3]f32, target.positions);
        if (target.normals) |items| try add(allocator, streams, [3]f32, items);
    };
}

fn shorten(primitive: *gltf.Primitive, count: usize) void {
    primitive.mesh.vertices = primitive.mesh.vertices[0..count];
    if (primitive.skin_vertices) |*items| items.* = items.*[0..count];
    if (primitive.colors) |*items| items.* = items.*[0..count];
    if (primitive.uvs1) |*items| items.* = items.*[0..count];
    if (primitive.morph) |morph| for (@constCast(morph.targets)) |*target| {
        target.positions = target.positions[0..count];
        if (target.normals) |*items| items.* = items.*[0..count];
    };
}

test {
    _ = @import("mesh_prepare_tests.zig");
}
