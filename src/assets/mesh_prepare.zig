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

/// Most indices that are copied for meshes that share them (`ownStreams`): a small
/// file can have one long list of them worn by a thousand skins.
const max_copied: usize = 1 << 26;

/// Most looks that `mesh_order.cacheOrder` may take for all of a model: for each
/// triangle it takes at a vertex it looks at all that are left there. A model has some
/// forty for a vertex; one whose triangles all meet in one point, which a file of a few
/// hundred bytes can say, would have a million times a million.
const max_looks: u64 = 1 << 30;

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
    return arrangeWithin(scratch, model, max_looks);
}

/// `arrange` in no more than `looks` (`max_looks`): a mesh that would take more than
/// are left keeps the order of its triangles.
pub fn arrangeWithin(scratch: Allocator, model: *gltf.Model, looks: u64) error{OutOfMemory}!Arranged {
    var left = looks;
    var sum: Arranged = .{};
    // Drawn as the file has it, which is only slower.
    if (!try ownStreams(scratch, model)) return sum;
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
        try arrangeOne(scratch, primitive, blends(model, primitive), &left, &sum);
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

/// Give each mesh that is arranged its streams for itself, in the model's memory.
/// A mesh that several skins wear, or a skin and a plain node, has its vertices
/// once for each, where that one is at rest, and all else in one array for all
/// (`gltf.Loader.posePrimitives`): put in order for one, it would be wrong for the
/// others. False, with nothing done, when that is too much to copy.
fn ownStreams(scratch: Allocator, model: *gltf.Model) error{OutOfMemory}!bool {
    var placed: std.AutoHashMapUnmanaged([*]const Vertex, void) = .empty;
    defer placed.deinit(scratch);
    var owned: std.AutoHashMapUnmanaged([*]const u32, void) = .empty;
    defer owned.deinit(scratch);
    var sharing: std.ArrayList(*gltf.Primitive) = .empty;
    defer sharing.deinit(scratch);
    var copied: usize = 0;
    for (model.primitives) |*primitive| {
        if ((try placed.getOrPut(scratch, primitive.mesh.vertices.ptr)).found_existing) continue;
        if (!(try owned.getOrPut(scratch, primitive.mesh.indices.ptr)).found_existing) continue;
        try sharing.append(scratch, primitive);
        copied += primitive.mesh.indices.len;
        if (copied > max_copied) return false;
    }
    const arena = model.arena.allocator();
    for (sharing.items) |primitive| {
        primitive.mesh.indices = try arena.dupe(u32, primitive.mesh.indices);
        if (primitive.skin_vertices) |*items| items.* = try arena.dupe(gltf.SkinVertex, items.*);
        if (primitive.colors) |*items| items.* = try arena.dupe([4]u8, items.*);
        if (primitive.uvs1) |*items| items.* = try arena.dupe([2]f32, items.*);
        // How far a shape moves its points each copy has for itself.
        if (primitive.morph) |*morph| for (@constCast(morph.targets)) |*target| {
            if (target.vertices) |listed| target.vertices = try arena.dupe(u32, listed);
        };
    }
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

fn arrangeOne(scratch: Allocator, primitive: *gltf.Primitive, keep_order: bool, looks: *u64, sum: *Arranged) error{OutOfMemory}!void {
    const vertex_count = primitive.mesh.vertices.len;
    // The loader's arena made these for this model alone.
    const indices = @constCast(primitive.mesh.indices);
    const before = try mesh_order.measure(scratch, indices, vertex_count);

    var streams: std.ArrayList(mesh_order.Stream) = .empty;
    defer streams.deinit(scratch);
    try eachStream(primitive, scratch, &streams, appendStream);
    // What its shapes do to a vertex tells it from another one there.
    const carried = try shapeKeys(scratch, primitive);
    defer scratch.free(carried);
    if (carried.len > 0) try appendStream(scratch, &streams, ShapeKey, carried);
    const kept = try scratch.alloc(u32, vertex_count);
    defer scratch.free(kept);
    const order = try scratch.dupe(u32, indices);
    defer scratch.free(order);
    const count = try mesh_order.weld(scratch, order, streams.items, kept);
    const welded = try scratch.alloc(Vertex, count);
    defer scratch.free(welded);
    for (welded, kept[0..count]) |*vertex, old| vertex.* = primitive.mesh.vertices[old];

    var as_is = keep_order or try mesh_order.hasCoincidentTriangles(scratch, order, welded) or !try afford(scratch, looks, order, count);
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
    try moveShapes(scratch, primitive, from);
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

/// Take what putting `indices` in order costs from the `looks` that are left; false,
/// with nothing taken, when it is more.
fn afford(scratch: Allocator, looks: *u64, indices: []const u32, vertex_count: usize) error{OutOfMemory}!bool {
    const around = try scratch.alloc(u32, vertex_count);
    defer scratch.free(around);
    @memset(around, 0);
    var cost: u64 = 0;
    for (indices) |index| {
        around[index] += 1;
        cost +|= around[index];
    }
    if (cost > looks.*) return false;
    looks.* -= cost;
    return true;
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

/// Every array `primitive` has one entry per vertex of, its shapes aside
/// (`shapeKeys`, `moveShapes`). A new one is added here, in `ownStreams` and in `shorten`, or its vertices stop
/// matching (`mesh_prepare_tests` counts the primitive's fields).
fn eachStream(primitive: *const gltf.Primitive, allocator: Allocator, streams: *std.ArrayList(mesh_order.Stream), comptime add: anytype) error{OutOfMemory}!void {
    try add(allocator, streams, Vertex, primitive.mesh.vertices);
    if (primitive.skin_vertices) |items| try add(allocator, streams, gltf.SkinVertex, items);
    if (primitive.colors) |items| try add(allocator, streams, [4]u8, items);
    if (primitive.uvs1) |items| try add(allocator, streams, [2]f32, items);
}

/// What all of a mesh's shapes do to one vertex, in two halves.
const ShapeKey = [2]u64;

/// One for each vertex, in `scratch`; none for a mesh with no shapes.
fn shapeKeys(scratch: Allocator, primitive: *const gltf.Primitive) error{OutOfMemory}![]ShapeKey {
    const morph = primitive.morph orelse return &.{};
    const keys = try scratch.alloc(ShapeKey, primitive.mesh.vertices.len);
    @memset(keys, @splat(0));
    for (morph.targets, 0..) |*target, index| for (target.positions, 0..) |position, entry| {
        const normal: [3]f32 = if (target.normals) |turns| turns[entry] else @splat(0);
        const move = [6]f32{ position[0], position[1], position[2], normal[0], normal[1], normal[2] };
        // A shape that lists every vertex may leave this one where it is.
        if (std.mem.allEqual(f32, &move, 0)) continue;
        for (&keys[target.vertexOf(entry)], 0..) |*half, side| {
            half.* = std.hash.Wyhash.hash(half.* +% index *% 2 +% side, std.mem.asBytes(&move));
        }
    };
    return keys;
}

/// The shapes of a mesh whose vertex `new` was `from[new]`.
fn moveShapes(scratch: Allocator, primitive: *gltf.Primitive, from: []const u32) error{OutOfMemory}!void {
    const morph = primitive.morph orelse return;
    const gone = std.math.maxInt(u32);
    const now = try scratch.alloc(u32, primitive.mesh.vertices.len);
    defer scratch.free(now);
    @memset(now, gone);
    for (from, 0..) |old, new| now[old] = @intCast(new);
    const Entry = struct {
        vertex: u32,
        old: u32,

        fn before(_: void, first: @This(), second: @This()) bool {
            return first.vertex < second.vertex;
        }
    };
    const entries = try scratch.alloc(Entry, from.len);
    defer scratch.free(entries);
    const room = try scratch.alloc([3]f32, from.len);
    defer scratch.free(room);
    // The loader's arena made the shapes for this model alone.
    for (@constCast(morph.targets)) |*target| {
        var count: usize = 0;
        if (target.vertices) |listed| {
            for (listed, 0..) |vertex, entry| {
                // One of a pair that became one vertex.
                if (now[vertex] == gone) continue;
                entries[count] = .{ .vertex = now[vertex], .old = @intCast(entry) };
                count += 1;
            }
            std.mem.sort(Entry, entries[0..count], {}, Entry.before);
            const kept = @constCast(listed[0..count]);
            for (kept, entries[0..count]) |*vertex, entry| vertex.* = entry.vertex;
            target.vertices = kept;
        } else {
            for (entries, from) |*entry, old| entry.old = old;
            count = from.len;
        }
        target.positions = rearranged(target.positions, entries[0..count], room);
        if (target.normals) |turns| target.normals = rearranged(turns, entries[0..count], room);
    }
}

fn rearranged(moves: []const [3]f32, entries: anytype, room: [][3]f32) []const [3]f32 {
    for (room[0..entries.len], entries) |*move, entry| move.* = moves[entry.old];
    @memcpy(@constCast(moves[0..entries.len]), room[0..entries.len]);
    return moves[0..entries.len];
}

fn shorten(primitive: *gltf.Primitive, count: usize) void {
    primitive.mesh.vertices = primitive.mesh.vertices[0..count];
    if (primitive.skin_vertices) |*items| items.* = items.*[0..count];
    if (primitive.colors) |*items| items.* = items.*[0..count];
    if (primitive.uvs1) |*items| items.* = items.*[0..count];
}

test {
    _ = @import("mesh_prepare_tests.zig");
}
