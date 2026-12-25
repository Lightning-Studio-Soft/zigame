//! **A loaded mesh's detail levels** (docs/ASSETS.md → "Detail levels"): what
//! `mesh_simplify.zig` is told about a primitive, so a level keeps what the
//! full mesh looks like and moves like.
//!
//! - The picture on it: how far a texture slides, in metres on the surface
//!   (the UVs times how many metres one of them covers).
//! - Its skin: the middle of the joints a vertex follows, as a place in the
//!   mesh. Where two neighbours follow the same joints it is the same, and
//!   where the skin bends it is not, so the bend keeps its rings.
//! - Its morph targets: how far they carry a vertex, all of them folded into
//!   one move.
//! - Its shading: the normals, and the file's colours.
//!
//! Core tier: no GPU.
const std = @import("std");
const zm = @import("zmath");
const gltf = @import("gltf.zig");
const cooked = @import("cooked.zig");
const mesh_order = @import("mesh_order.zig");
const mesh_prepare = @import("mesh_prepare.zig");
const mesh_simplify = @import("mesh_simplify.zig");

const Allocator = std.mem.Allocator;
pub const Level = mesh_simplify.Level;

/// Meshes of fewer triangles are drawn as they are: a level would save less
/// than keeping it costs.
pub const fewest_triangles = 300;

/// A change of normal by 1 (60 degrees) over a patch, as a share of moving
/// the patch by its own size. The same for a colour from black to white.
const normal_weight = 0.5;
const color_weight = 0.5;

pub const options = mesh_simplify.Options{};

/// Make every primitive's levels. Primitives of one mesh (a wheel placed four
/// times) share theirs. They are the model's own, freed with it. `store` keeps
/// them between runs.
pub fn attach(scratch: Allocator, model: *gltf.Model, store: ?cooked.Store) error{OutOfMemory}!void {
    const keep = model.arena.allocator();
    for (@constCast(model.primitives), 0..) |*primitive, index| {
        primitive.levels = for (model.primitives[0..index]) |*earlier| {
            if (earlier.mesh.indices.ptr == primitive.mesh.indices.ptr and earlier.mesh.vertices.ptr == primitive.mesh.vertices.ptr) break earlier.levels;
        } else try buildOrRead(keep, scratch, model, primitive, store);
    }
}

/// Which maker a kept file is from. The next number when the same mesh gives
/// other levels: `options`, `describe` or the simplifier changed.
const kept_version = "levels 1";

fn buildOrRead(out: Allocator, scratch: Allocator, model: *const gltf.Model, primitive: *const gltf.Primitive, store: ?cooked.Store) error{OutOfMemory}![]Level {
    if (!wants(model, primitive)) return &.{};
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const input = try describe(arena.allocator(), model, primitive);
    const place = store orelse return make(out, scratch, primitive, input);
    var maker = cooked.KeyMaker.init(kept_version);
    maker.add(std.mem.sliceAsBytes(input.positions));
    maker.add(std.mem.sliceAsBytes(input.indices));
    maker.add(std.mem.sliceAsBytes(input.moves.values));
    maker.add(std.mem.sliceAsBytes(input.shades.values));
    const key = maker.key();
    if (place.read(scratch, key)) |bytes| {
        defer scratch.free(bytes);
        if (try unpack(out, bytes, primitive)) |levels| return levels;
    }
    const levels = try make(out, scratch, primitive, input);
    const bytes = pack(scratch, levels) catch return levels;
    defer scratch.free(bytes);
    place.keep(scratch, key, bytes);
    return levels;
}

/// The levels as `unpack` reads them: how many, then each one's error, length
/// and triangles.
pub fn pack(allocator: Allocator, levels: []const Level) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &std.mem.toBytes(@as(u32, @intCast(levels.len))));
    for (levels) |level| {
        try out.appendSlice(allocator, &std.mem.toBytes(level.err));
        try out.appendSlice(allocator, &std.mem.toBytes(@as(u32, @intCast(level.indices.len))));
        try out.appendSlice(allocator, std.mem.sliceAsBytes(level.indices));
    }
    return out.toOwnedSlice(allocator);
}

/// Null when `bytes` are no levels of `primitive`: each must be smaller than
/// the one before, stray no less, and name only vertices there are.
pub fn unpack(out: Allocator, bytes: []const u8, primitive: *const gltf.Primitive) error{OutOfMemory}!?[]Level {
    var walk = cooked.Walk{ .bytes = bytes };
    const count = walk.number(u32) orelse return null;
    if (count > options.most_levels) return null;
    const levels = try out.alloc(Level, count);
    var made: usize = 0;
    errdefer {
        for (levels[0..made]) |level| out.free(level.indices);
        out.free(levels);
    }
    var last = primitive.mesh.indices.len;
    var err: f32 = 0;
    const whole = while (made < count) {
        const strays = walk.number(f32) orelse break false;
        const length = walk.number(u32) orelse break false;
        if (!(strays >= err) or !std.math.isFinite(strays) or length == 0 or length % 3 != 0 or length >= last) break false;
        const list = walk.slice(length * 4) orelse break false;
        const indices = try out.alloc(u32, length);
        levels[made] = .{ .indices = indices, .err = strays };
        made += 1;
        @memcpy(std.mem.sliceAsBytes(indices), list);
        if (std.mem.max(u32, indices) >= primitive.mesh.vertices.len) break false;
        last = length;
        err = strays;
    } else walk.done();
    if (whole) return levels;
    for (levels[0..made]) |level| out.free(level.indices);
    out.free(levels);
    return null;
}

/// The levels of `primitive`, finest first, each in the order the GPU draws
/// fastest. Empty when the mesh is small, sees through, or nothing can go.
pub fn build(out: Allocator, scratch: Allocator, model: *const gltf.Model, primitive: *const gltf.Primitive) error{OutOfMemory}![]Level {
    if (!wants(model, primitive)) return &.{};
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    return make(out, scratch, primitive, try describe(arena.allocator(), model, primitive));
}

fn wants(model: *const gltf.Model, primitive: *const gltf.Primitive) bool {
    return primitive.mesh.indices.len >= fewest_triangles * 3 and !mesh_prepare.blends(model, primitive);
}

fn make(out: Allocator, scratch: Allocator, primitive: *const gltf.Primitive, input: mesh_simplify.Input) error{OutOfMemory}![]Level {
    const levels = try mesh_simplify.chain(out, scratch, input, options);
    errdefer free(out, levels);
    for (levels) |level| try mesh_order.cacheOrder(scratch, @constCast(level.indices), primitive.mesh.vertices.len);
    return levels;
}

pub fn free(allocator: Allocator, levels: []const Level) void {
    for (levels) |level| allocator.free(level.indices);
    allocator.free(levels);
}

/// `primitive` as the simplifier measures it. Everything is `arena`'s.
pub fn describe(arena: Allocator, model: *const gltf.Model, primitive: *const gltf.Primitive) error{OutOfMemory}!mesh_simplify.Input {
    const vertices = primitive.mesh.vertices;
    const positions = try arena.alloc([3]f32, vertices.len);
    for (positions, vertices) |*slot, vertex| slot.* = .{ vertex.px, vertex.py, vertex.pz };

    var moves = Columns{ .rows = vertices.len };
    const uvs = try arena.alloc([2]f32, vertices.len);
    for (uvs, vertices) |*slot, vertex| slot.* = .{ vertex.u, vertex.v };
    try addPicture(arena, &moves, primitive, uvs);
    if (primitive.uvs1) |second| try addPicture(arena, &moves, primitive, second);
    if (primitive.skin_vertices) |skinned| {
        if (primitive.skin) |skin| if (skin < model.skins.len) try addSkin(arena, &moves, &model.skins[skin], skinned);
    }
    if (primitive.morph) |morph| try addMorph(arena, &moves, &morph, primitive.mesh.vertices.len);

    var shades = Columns{ .rows = vertices.len };
    const normals = try arena.alloc([3]f32, vertices.len);
    for (normals, vertices) |*slot, vertex| slot.* = .{ vertex.nx * normal_weight, vertex.ny * normal_weight, vertex.nz * normal_weight };
    try shades.add(arena, 3, normals);
    if (primitive.colors) |colors| {
        const painted = try arena.alloc([4]f32, vertices.len);
        for (painted, colors) |*slot, color| for (slot, color) |*value, byte| {
            value.* = @as(f32, @floatFromInt(byte)) / 255 * color_weight;
        };
        try shades.add(arena, 4, painted);
    }
    return .{
        .positions = positions,
        .indices = primitive.mesh.indices,
        .moves = try moves.weave(arena),
        .shades = try shades.weave(arena),
    };
}

/// Lists of numbers per vertex, woven into one at the end.
const Columns = struct {
    rows: usize,
    lists: [8]struct { width: usize, values: []const f32 } = undefined,
    len: usize = 0,

    fn add(self: *Columns, _: Allocator, comptime width: usize, values: []const [width]f32) error{OutOfMemory}!void {
        for (values) |row| for (row) |value| if (!std.math.isFinite(value)) return;
        self.lists[self.len] = .{ .width = width, .values = @as([*]const f32, @ptrCast(values.ptr))[0 .. values.len * width] };
        self.len += 1;
    }

    fn weave(self: *const Columns, arena: Allocator) error{OutOfMemory}!mesh_simplify.Attributes {
        var width: usize = 0;
        for (self.lists[0..self.len]) |list| width += list.width;
        const values = try arena.alloc(f32, width * self.rows);
        for (0..self.rows) |row| {
            var at = row * width;
            for (self.lists[0..self.len]) |list| {
                @memcpy(values[at..][0..list.width], list.values[row * list.width ..][0..list.width]);
                at += list.width;
            }
        }
        return .{ .count = width, .values = values };
    }
};

/// A set of UVs in metres: one unit of them covers this much of the surface.
fn addPicture(arena: Allocator, moves: *Columns, primitive: *const gltf.Primitive, uvs: []const [2]f32) error{OutOfMemory}!void {
    const vertices = primitive.mesh.vertices;
    const indices = primitive.mesh.indices;
    var surface: f64 = 0;
    var picture: f64 = 0;
    var at: usize = 0;
    while (at + 2 < indices.len) : (at += 3) {
        const corners = indices[at..][0..3];
        var p: [3][3]f64 = undefined;
        for (&p, corners) |*slot, index| slot.* = .{ vertices[index].px, vertices[index].py, vertices[index].pz };
        const u = [3]f64{ p[1][0] - p[0][0], p[1][1] - p[0][1], p[1][2] - p[0][2] };
        const v = [3]f64{ p[2][0] - p[0][0], p[2][1] - p[0][1], p[2][2] - p[0][2] };
        const n = [3]f64{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
        surface += @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        const a = uvs[corners[0]];
        const b = uvs[corners[1]];
        const c = uvs[corners[2]];
        picture += @abs((@as(f64, b[0]) - a[0]) * (@as(f64, c[1]) - a[1]) - (@as(f64, c[0]) - a[0]) * (@as(f64, b[1]) - a[1]));
    }
    // No picture is laid on it: every vertex at one spot, or along a line.
    if (!(picture > surface * 1e-9) or !(surface > 0)) return;
    const metres: f32 = @floatCast(@sqrt(surface / picture));
    if (!std.math.isFinite(metres)) return;
    const laid = try arena.alloc([2]f32, uvs.len);
    for (laid, uvs) |*slot, uv| slot.* = .{ uv[0] * metres, uv[1] * metres };
    try moves.add(arena, 2, laid);
}

/// Where the joints each vertex follows are, weighed as it follows them.
fn addSkin(arena: Allocator, moves: *Columns, skin: *const gltf.Skin, skinned: []const gltf.SkinVertex) error{OutOfMemory}!void {
    const places = try arena.alloc([3]f32, skin.inverse_bind.len);
    var low: [3]f32 = @splat(std.math.floatMax(f32));
    var high: [3]f32 = @splat(-std.math.floatMax(f32));
    for (places, skin.inverse_bind) |*place, inverse| {
        const bind = zm.inverse(inverse);
        place.* = .{ bind[3][0], bind[3][1], bind[3][2] };
        for (0..3) |axis| {
            low[axis] = @min(low[axis], place[axis]);
            high[axis] = @max(high[axis], place[axis]);
        }
    }
    // Two joints at one spot (a twist bone) still turn apart.
    const spread = 0.05 * @max(high[0] - low[0], @max(high[1] - low[1], high[2] - low[2]));
    for (places, 0..) |*place, joint| for (place, 0..) |*value, axis| {
        value.* += spread * sign(joint, axis);
    };
    const middles = try arena.alloc([3]f32, skinned.len);
    for (middles, skinned) |*middle, vertex| {
        middle.* = .{ 0, 0, 0 };
        for (vertex.joints, vertex.weights) |joint, weight| {
            if (joint >= places.len) continue;
            for (middle, places[joint]) |*value, place| value.* += place * weight;
        }
    }
    try moves.add(arena, 3, middles);
}

/// Every target's move summed, each axis with a sign of its own: two vertices
/// the targets carry differently end up differently placed.
fn addMorph(arena: Allocator, moves: *Columns, morph: *const gltf.Morph, vertices: usize) error{OutOfMemory}!void {
    if (morph.targets.len == 0) return;
    const sums = try arena.alloc([3]f32, vertices);
    @memset(sums, .{ 0, 0, 0 });
    for (morph.targets, 0..) |*target, index| {
        const signs = [3]f32{ sign(index, 0), sign(index, 1), sign(index, 2) };
        for (target.positions, 0..) |move, entry| for (&sums[target.vertexOf(entry)], move, signs) |*value, distance, way| {
            value.* += distance * way;
        };
    }
    try moves.add(arena, 3, sums);
}

/// 1 or -1, the same every time.
fn sign(index: usize, axis: usize) f32 {
    const key = [2]u64{ index, axis };
    return if (std.hash.Wyhash.hash(0x1e7e15, std.mem.asBytes(&key)) & 1 == 0) 1 else -1;
}

test {
    _ = @import("mesh_levels_tests.zig");
}
