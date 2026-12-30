//! **A mesh as rays meet it** (docs/RENDERING.md → "The scene rays are traced
//! through"): its triangles in the order of their tree (`gpu/trace_bvh.zig`), packed
//! the way `shaders/trace_scene.wgsl` reads them, and that shader's walk done here on
//! the CPU for the tests.
//!
//! One block of `[4]u32` words holds it all, so moving a mesh inside the GPU's
//! buffer changes nothing in it: the nodes, then three words a triangle (a
//! corner, two edges, the three normals), then one word a triangle for how it
//! looks (three texture coordinates and its vertex colour).
//!
//! Core tier: no GPU. Deterministic.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const glow_share = @import("glow_share.zig");
const trace_bvh = @import("trace_bvh.zig");

const Allocator = std.mem.Allocator;
const Vertex = mesh_mod.Vertex;

/// What the GPU's buffers are counted in: a `vec4<u32>`.
pub const Word = [4]u32;

/// Words of one node, one triangle's shape and one triangle's look.
pub const node_words = @sizeOf(trace_bvh.Node) / @sizeOf(Word);
pub const shape_words = @sizeOf(Shape) / @sizeOf(Word);
pub const look_words = @sizeOf(Look) / @sizeOf(Word);

/// A triangle's shape: what a ray is tested against, and which way it faces.
pub const Shape = extern struct {
    corner: [3]f32,
    /// The normals at the corners, each two halves of an octahedron.
    normal_a: u32,
    edge_ab: [3]f32,
    normal_b: u32,
    edge_ac: [3]f32,
    normal_c: u32,
};

/// What a triangle looks like.
pub const Look = extern struct {
    /// The corners' texture coordinates, as 16-bit shares of the mesh's `uv_box`.
    uv: [3]u32,
    /// The mean of the corners' vertex colours, red in the low byte.
    paint: u32,
};

comptime {
    std.debug.assert(@sizeOf(Shape) == 48 and @sizeOf(Look) == 16);
}

/// Where a mesh's texture coordinates lie: `lo + share * size`.
pub const UvBox = struct {
    lo: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 1, 1 },
};

/// The triangles to trace. A corner that names no vertex, or isn't a number,
/// drops its triangle: the file they came from can hold anything.
pub const Input = struct {
    vertices: []const Vertex,
    indices: []const u32,
    /// Vertex colours, as many as `vertices`, or none.
    paint: ?[]const [4]u8 = null,
};

/// A mesh ready to be traced. Owns its words.
pub const TraceMesh = struct {
    words: []Word,
    nodes: u32,
    triangles: u32,
    uv_box: UvBox,
    bounds: trace_bvh.Box,
    /// How much of itself it shows.
    faces: glow_share.Faces,
    /// Its sides look outward and shut something in: no sheet, and no room that is seen from within.
    closed: bool,
    /// Room its walk needs (`trace_bvh.stack_size`).
    stack: u32,

    pub fn deinit(self: *TraceMesh, allocator: Allocator) void {
        allocator.free(self.words);
        self.* = undefined;
    }

    /// The first word of the triangles' shapes.
    pub fn shapesAt(self: *const TraceMesh) u32 {
        return self.nodes * node_words;
    }

    /// The first word of the triangles' looks.
    pub fn looksAt(self: *const TraceMesh) u32 {
        return self.shapesAt() + self.triangles * shape_words;
    }

    pub fn nodeSlice(self: *const TraceMesh) []const trace_bvh.Node {
        return @ptrCast(self.words[0..self.shapesAt()]);
    }

    pub fn shapes(self: *const TraceMesh) []const Shape {
        return @ptrCast(self.words[self.shapesAt()..self.looksAt()]);
    }

    pub fn looks(self: *const TraceMesh) []const Look {
        return @ptrCast(self.words[self.looksAt()..]);
    }

    /// Fill `marks` with places spread evenly over the triangles, the same ones every time.
    /// The area of them all, 0 without a triangle: then `marks` are left as they are.
    pub fn mark(self: *const TraceMesh, marks: []glow_share.Mark) f32 {
        var area: f32 = 0;
        for (self.shapes()) |*shape| area += lengthOf(cross(shape.edge_ab, shape.edge_ac)) / 2;
        if (!(area > 0)) return 0;
        const step = area / @as(f32, @floatFromInt(marks.len));
        var passed: f32 = 0;
        var filled: usize = 0;
        for (self.shapes(), self.looks(), 1..) |*shape, *look, number| {
            const turned = cross(shape.edge_ab, shape.edge_ac);
            const twice = lengthOf(turned);
            passed += twice / 2;
            // What the sum lost by rounding is on the last one.
            while (filled < marks.len and ((@as(f32, @floatFromInt(filled)) + 0.5) * step <= passed or number == self.triangles)) : (filled += 1) {
                // Two irrational steps leave no gaps and no rows.
                const turn: f32 = @floatFromInt(filled);
                var second = @mod(0.5 + turn * 0.7548777, 1);
                var third = @mod(0.5 + turn * 0.5698403, 1);
                if (second + third > 1) {
                    second = 1 - second;
                    third = 1 - third;
                }
                const place = &marks[filled];
                for (&place.at, &place.outward, shape.corner, shape.edge_ab, shape.edge_ac, turned) |*at, *outward, corner, edge_ab, edge_ac, part| {
                    at.* = corner + edge_ab * second + edge_ac * third;
                    outward.* = part / @max(twice, 1.0e-30);
                }
                for (&place.uv, self.uv_box.lo, self.uv_box.size, [2]u5{ 0, 16 }) |*uv, lo, size, shift| {
                    var shares: [3]f32 = undefined;
                    for (&shares, look.uv) |*share, both| share.* = @as(f32, @floatFromInt(both >> shift & 0xffff)) / 65535;
                    uv.* = lo + size * (shares[0] * (1 - second - third) + shares[1] * second + shares[2] * third);
                }
            }
        }
        return area;
    }

    /// The nearest triangle `ray` meets before `limit` lengths of it, or any one
    /// at all when `any`.
    pub fn trace(self: *const TraceMesh, ray: trace_bvh.Ray, limit: f32, any: bool) ?Hit {
        var search: Search = .{ .shapes = self.shapes(), .ray = ray, .any = any };
        var nearest = limit;
        trace_bvh.walk(self.nodeSlice(), ray, &nearest, &search);
        return search.found;
    }
};

/// Where a ray met a triangle.
pub const Hit = struct {
    /// Lengths of the ray's direction.
    at: f32,
    triangle: u32,
    /// The weights of the second and the third corner.
    second: f32,
    third: f32,
    /// Met from behind: the surface faces away from where the ray came from.
    behind: bool,
};

const Search = struct {
    shapes: []const Shape,
    ray: trace_bvh.Ray,
    any: bool,
    found: ?Hit = null,

    pub fn leaf(self: *Search, first: u32, count: u32, limit: *f32) bool {
        for (self.shapes[first..][0..count], first..) |*shape, triangle| {
            var hit = meets(shape, self.ray, limit.*) orelse continue;
            hit.triangle = @intCast(triangle);
            limit.* = hit.at;
            self.found = hit;
            if (self.any) return true;
        }
        return false;
    }
};

fn cross(left: [3]f32, right: [3]f32) [3]f32 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

fn lengthOf(vector: [3]f32) f32 {
    return @sqrt(dot(vector, vector));
}

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// How far past a triangle's edge a ray still meets it, as a share of the
/// triangle: neighbours overlap by a hair instead of leaving a crack for light.
pub const edge_slack: f32 = 1.0e-6;

/// Möller and Trumbore's test, as the shader does it.
pub fn meets(shape: *const Shape, ray: trace_bvh.Ray, limit: f32) ?Hit {
    const across = cross(ray.direction, shape.edge_ac);
    const determinant = dot(shape.edge_ab, across);
    if (determinant == 0) return null;
    const over = 1.0 / determinant;
    const from = [3]f32{ ray.origin[0] - shape.corner[0], ray.origin[1] - shape.corner[1], ray.origin[2] - shape.corner[2] };
    const second = dot(from, across) * over;
    const around = cross(from, shape.edge_ab);
    const third = dot(ray.direction, around) * over;
    const at = dot(shape.edge_ac, around) * over;
    if (!(second >= -edge_slack and third >= -edge_slack and second + third <= 1.0 + edge_slack and at > 0 and at < limit)) return null;
    return .{ .at = at, .triangle = 0, .second = second, .third = third, .behind = determinant < 0 };
}

/// A unit vector as two signed halves of an octahedron, x in the low half
/// (`unpack2x16snorm` undoes it; Cigolle and others 2014).
pub fn packNormal(normal: [3]f32) u32 {
    const size = @abs(normal[0]) + @abs(normal[1]) + @abs(normal[2]);
    if (!(size > 0) or !std.math.isFinite(size)) return packNormal(.{ 0, 1, 0 });
    const upper = [2]f32{ normal[0] / size, normal[1] / size };
    const flat = if (normal[2] >= 0) upper else [2]f32{
        (1 - @abs(upper[1])) * std.math.copysign(@as(f32, 1), upper[0]),
        (1 - @abs(upper[0])) * std.math.copysign(@as(f32, 1), upper[1]),
    };
    return @as(u32, snorm(flat[0])) | @as(u32, snorm(flat[1])) << 16;
}

fn snorm(value: f32) u16 {
    const whole: i16 = @intFromFloat(@round(std.math.clamp(value, -1, 1) * 32767));
    return @bitCast(whole);
}

/// `packNormal` undone.
pub fn unpackNormal(packed_normal: u32) [3]f32 {
    var flat: [2]f32 = undefined;
    for (&flat, [2]u16{ @truncate(packed_normal), @truncate(packed_normal >> 16) }) |*lane, half| {
        lane.* = @max(@as(f32, @floatFromInt(@as(i16, @bitCast(half)))) / 32767.0, -1);
    }
    var normal = [3]f32{ flat[0], flat[1], 1 - @abs(flat[0]) - @abs(flat[1]) };
    const under = @max(-normal[2], 0);
    normal[0] -= std.math.copysign(under, normal[0]);
    normal[1] -= std.math.copysign(under, normal[1]);
    const size = @sqrt(dot(normal, normal));
    return .{ normal[0] / size, normal[1] / size, normal[2] / size };
}

/// A share of 0 to 1 in 16 bits.
fn unorm(share: f32) u16 {
    return @intFromFloat(@round(std.math.clamp(share, 0, 1) * 65535));
}

/// What a closed mesh holds is more than this share of the box around it. A wall that stands askew in there holds little of it.
const least_held = 1.0e-3;

fn position(vertex: Vertex) [3]f32 {
    return .{ vertex.px, vertex.py, vertex.pz };
}

/// Pack `input`'s triangles and build their tree.
pub fn build(allocator: Allocator, input: Input) Allocator.Error!TraceMesh {
    const wanted = @min(input.indices.len / 3, trace_bvh.most_items);
    const boxes = try allocator.alloc(trace_bvh.Box, wanted);
    defer allocator.free(boxes);
    var uv_lo: [2]f32 = @splat(std.math.floatMax(f32));
    var uv_hi: [2]f32 = @splat(-std.math.floatMax(f32));
    for (boxes, 0..) |*box, triangle| {
        // Inside out: the builder leaves it out.
        box.* = .{ .min = .{ 1, 1, 1 }, .max = .{ 0, 0, 0 } };
        const corners = cornersOf(input, triangle) orelse continue;
        const shape = shapeOf(corners) orelse continue;
        _ = shape;
        var lo = position(corners[0]);
        var hi = lo;
        for (corners[1..]) |corner| {
            for (&lo, &hi, position(corner)) |*low, *high, value| {
                low.* = @min(low.*, value);
                high.* = @max(high.*, value);
            }
        }
        box.* = .{ .min = lo, .max = hi };
        for (corners) |corner| {
            for (&uv_lo, &uv_hi, [2]f32{ corner.u, corner.v }) |*low, *high, value| {
                if (!std.math.isFinite(value)) continue;
                low.* = @min(low.*, value);
                high.* = @max(high.*, value);
            }
        }
    }
    var tree = try trace_bvh.build(allocator, boxes, .{});
    defer tree.deinit(allocator);
    if (tree.stack > trace_bvh.stack_size / 2) {
        // Half the walk's room is the scene's: a mesh this deep takes a plainer tree.
        const balanced = try trace_bvh.build(allocator, boxes, .{ .balanced = true });
        tree.deinit(allocator);
        tree = balanced;
    }

    var uv_box: UvBox = .{};
    for (&uv_box.lo, &uv_box.size, uv_lo, uv_hi) |*lo, *size, low, high| {
        if (low > high) continue;
        lo.* = low;
        size.* = @max(high - low, 1.0e-6);
    }
    const triangles: u32 = @intCast(tree.order.len);
    const nodes: u32 = @intCast(tree.nodes.len);
    const words = try allocator.alloc(Word, @as(usize, nodes) * node_words + @as(usize, triangles) * (shape_words + look_words));
    errdefer allocator.free(words);
    var mesh: TraceMesh = .{ .words = words, .nodes = nodes, .triangles = triangles, .uv_box = uv_box, .bounds = tree.bounds, .faces = .{}, .closed = false, .stack = tree.stack };
    @memcpy(@constCast(mesh.nodeSlice()), tree.nodes);
    var middle: [3]f32 = undefined;
    var room: f32 = 1;
    for (&middle, tree.bounds.min, tree.bounds.max) |*lane, low, high| {
        lane.* = low + (high - low) * 0.5;
        room *= high - low;
    }
    var holds: f32 = 0;
    for (tree.order, @constCast(mesh.shapes()), @constCast(mesh.looks())) |triangle, *shape, *look| {
        const corners = cornersOf(input, triangle).?;
        shape.* = shapeOf(corners).?;
        mesh.faces.add(shape.edge_ab, shape.edge_ac);
        const from_middle = [3]f32{ shape.corner[0] - middle[0], shape.corner[1] - middle[1], shape.corner[2] - middle[2] };
        holds += dot(from_middle, cross(shape.edge_ab, shape.edge_ac)) / 6;
        look.* = .{ .uv = undefined, .paint = paintOf(input, triangle) };
        for (&look.uv, corners) |*share, corner| {
            const across = (corner.u - uv_box.lo[0]) / uv_box.size[0];
            const down = (corner.v - uv_box.lo[1]) / uv_box.size[1];
            share.* = @as(u32, unorm(if (std.math.isFinite(across)) across else 0)) | @as(u32, unorm(if (std.math.isFinite(down)) down else 0)) << 16;
        }
    }
    // What looks one way and what looks the other are as much around a closed thing. One without a bottom, as many in a kit, still counts.
    var uneven: f32 = 0;
    var both: f32 = 0;
    for (mesh.faces.along, mesh.faces.against) |along, against| {
        uneven += @abs(along - against);
        both += along + against;
    }
    mesh.closed = holds > room * least_held and uneven < both * 0.5;
    return mesh;
}

/// The three corners of `triangle`, wound so that the side its normals point to
/// is its front; null when an index names no vertex.
fn cornersOf(input: Input, triangle: usize) ?[3]Vertex {
    var corners: [3]Vertex = undefined;
    for (&corners, input.indices[triangle * 3 ..][0..3]) |*corner, index| {
        if (index >= input.vertices.len) return null;
        corner.* = input.vertices[index];
    }
    const face = cross(between(corners[0], corners[1]), between(corners[0], corners[2]));
    const shown = [3]f32{
        corners[0].nx + corners[1].nx + corners[2].nx,
        corners[0].ny + corners[1].ny + corners[2].ny,
        corners[0].nz + corners[1].nz + corners[2].nz,
    };
    if (dot(face, shown) < 0) std.mem.swap(Vertex, &corners[1], &corners[2]);
    return corners;
}

fn between(from: Vertex, to: Vertex) [3]f32 {
    return .{ to.px - from.px, to.py - from.py, to.pz - from.pz };
}

/// The packed shape; null for a triangle with no area or a corner that is no number.
fn shapeOf(corners: [3]Vertex) ?Shape {
    const edge_ab = between(corners[0], corners[1]);
    const edge_ac = between(corners[0], corners[2]);
    const face = cross(edge_ab, edge_ac);
    const area = dot(face, face);
    if (!(area > 0) or !std.math.isFinite(area) or !std.math.isFinite(dot(position(corners[0]), .{ 1, 1, 1 }))) return null;
    var normals: [3]u32 = undefined;
    for (&normals, corners) |*packed_normal, corner| {
        const own = [3]f32{ corner.nx, corner.ny, corner.nz };
        const size = dot(own, own);
        packed_normal.* = packNormal(if (size > 1.0e-12 and std.math.isFinite(size)) own else face);
    }
    return .{ .corner = position(corners[0]), .normal_a = normals[0], .edge_ab = edge_ab, .normal_b = normals[1], .edge_ac = edge_ac, .normal_c = normals[2] };
}

/// The mean vertex colour of `triangle`, white without any.
fn paintOf(input: Input, triangle: usize) u32 {
    const paint = input.paint orelse return 0xffff_ffff;
    var sums: [4]u32 = @splat(0);
    for (input.indices[triangle * 3 ..][0..3]) |index| {
        if (index >= paint.len) return 0xffff_ffff;
        for (&sums, paint[index]) |*sum, value| sum.* += value;
    }
    var mean: u32 = 0;
    for (sums, 0..) |sum, lane| mean |= ((sum + 1) / 3) << @intCast(8 * lane);
    return mean;
}

test {
    _ = @import("trace_mesh_tests.zig");
}
