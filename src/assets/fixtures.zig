//! Small glTF / GLB / PNG documents built in code: the loader's unit-test
//! fixtures and the sample assets `zig build fixtures -- <dir>` writes for
//! trying textured meshes in a project. Every builder returns bytes the caller
//! frees with the same allocator.
const std = @import("std");
const gltf = @import("gltf.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;

/// A base64 data URI (`data:application/octet-stream;base64,...`) for `bytes`.
pub fn dataUri(allocator: Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    const prefix = "data:application/octet-stream;base64,";
    const encoder = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, prefix.len + encoder.calcSize(bytes.len));
    @memcpy(out[0..prefix.len], prefix);
    _ = encoder.encode(out[prefix.len..], bytes);
    return out;
}

fn appendFloats(list: *std.ArrayList(u8), allocator: Allocator, values: []const f32) error{OutOfMemory}!void {
    for (values) |value| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, @bitCast(value), .little);
        try list.appendSlice(allocator, &bytes);
    }
}

fn appendU16(list: *std.ArrayList(u8), allocator: Allocator, values: []const u16) error{OutOfMemory}!void {
    for (values) |value| {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, value, .little);
        try list.appendSlice(allocator, &bytes);
    }
}

/// A single triangle in the XY plane, positions only (no normals, no indices),
/// with its buffer embedded as a data URI. Exercises flat normals + sequential
/// indices + the `.gltf` path.
pub fn triangleGltf(allocator: Allocator) error{OutOfMemory}![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    try appendFloats(&bin, allocator, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    const uri = try dataUri(allocator, bin.items);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame fixtures"}},
        \\"buffers":[{{"byteLength":36,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36,"target":34962}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}}],
        \\"meshes":[{{"name":"Triangle","primitives":[{{"attributes":{{"POSITION":0}}}}]}}],
        \\"nodes":[{{"name":"Tri","mesh":0}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{uri});
}

/// Two nodes sharing the triangle mesh: `Left` placed by TRS (translation −1 on
/// X), `Right` by a `matrix` (translation +1 on X, scale 2). Exercises both
/// transform forms, node names and the `#Name` selector.
pub fn twoNodeGltf(allocator: Allocator) error{OutOfMemory}![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    try appendFloats(&bin, allocator, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    const uri = try dataUri(allocator, bin.items);
    defer allocator.free(uri);
    return std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame fixtures"}},
        \\"buffers":[{{"byteLength":36,"uri":"{s}"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
        \\"meshes":[{{"name":"Triangle","primitives":[{{"attributes":{{"POSITION":0}}}}]}}],
        \\"nodes":[
        \\  {{"name":"Root","children":[1,2]}},
        \\  {{"name":"Left","mesh":0,"translation":[-1,0,0]}},
        \\  {{"name":"Right","mesh":0,"matrix":[2,0,0,0, 0,2,0,0, 0,0,2,0, 1,0,0,1]}}
        \\],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{uri});
}

/// Unit cube (1 m, centred) with per-face normals, UVs covering each face
/// once, uint16 indices, a `Crate` material (base colour 1, roughness 0.7,
/// metallic 0) whose base-colour texture is an embedded 8×8 two-tone PNG. The
/// node is named `Crate`. Written as a `.glb`.
pub fn cubeGlb(allocator: Allocator) (error{OutOfMemory} || png.EncodeError)![]u8 {
    return boxGlb(allocator, .{ 0.5, 0.5, 0.5 });
}

/// `cubeGlb` stretched to `half` extents on each axis — a pillar along the
/// FILE's Z (`.{ 0.1, 0.1, 0.8 }`) is what an up-axis test draws, because it
/// reads as lying down or standing up at a glance.
pub fn boxGlb(allocator: Allocator, half: [3]f32) (error{OutOfMemory} || png.EncodeError)![]u8 {
    return boxGlbAt(allocator, half, .{ 0, 0, 0 });
}

/// `boxGlb` with its node moved by `offset` — a model whose origin is NOT its
/// middle, the way most exports put a character's origin at its feet. What an
/// editor test needs to tell "the entity's origin" from "the model's box".
pub fn boxGlbAt(allocator: Allocator, half: [3]f32, offset: [3]f32) (error{OutOfMemory} || png.EncodeError)![]u8 {
    const hx = half[0];
    const hy = half[1];
    const hz = half[2];
    // Face order and winding match `scene/mesh/cube.zig` (CCW, outward normals).
    const faces = [6]struct { normal: [3]f32, corners: [4][3]f32 }{
        .{ .normal = .{ 0, 0, 1 }, .corners = .{ .{ -hx, -hy, hz }, .{ hx, -hy, hz }, .{ hx, hy, hz }, .{ -hx, hy, hz } } },
        .{ .normal = .{ 0, 0, -1 }, .corners = .{ .{ hx, -hy, -hz }, .{ -hx, -hy, -hz }, .{ -hx, hy, -hz }, .{ hx, hy, -hz } } },
        .{ .normal = .{ -1, 0, 0 }, .corners = .{ .{ -hx, -hy, -hz }, .{ -hx, -hy, hz }, .{ -hx, hy, hz }, .{ -hx, hy, -hz } } },
        .{ .normal = .{ 1, 0, 0 }, .corners = .{ .{ hx, -hy, hz }, .{ hx, -hy, -hz }, .{ hx, hy, -hz }, .{ hx, hy, hz } } },
        .{ .normal = .{ 0, 1, 0 }, .corners = .{ .{ -hx, hy, hz }, .{ hx, hy, hz }, .{ hx, hy, -hz }, .{ -hx, hy, -hz } } },
        .{ .normal = .{ 0, -1, 0 }, .corners = .{ .{ -hx, -hy, -hz }, .{ hx, -hy, -hz }, .{ hx, -hy, hz }, .{ -hx, -hy, hz } } },
    };
    const uvs = [4][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } };

    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    for (faces) |face| {
        for (face.corners) |corner| try appendFloats(&bin, allocator, &corner);
    }
    const normals_offset = bin.items.len;
    for (faces) |face| {
        for (0..4) |_| try appendFloats(&bin, allocator, &face.normal);
    }
    const uvs_offset = bin.items.len;
    for (faces) |_| {
        for (uvs) |uv| try appendFloats(&bin, allocator, &uv);
    }
    const indices_offset = bin.items.len;
    for (0..6) |face| {
        const base: u16 = @intCast(face * 4);
        try appendU16(&bin, allocator, &.{ base, base + 1, base + 2, base, base + 2, base + 3 });
    }
    const image_offset = bin.items.len;
    const image = try checkerPng(allocator, 2, 4, .{ 190, 140, 90, 255 }, .{ 140, 90, 50, 255 });
    defer allocator.free(image);
    try bin.appendSlice(allocator, image);
    while (bin.items.len % 4 != 0) try bin.append(allocator, 0);

    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[
        \\  {{"buffer":0,"byteOffset":0,"byteLength":{d},"target":34962}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d},"target":34962}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d},"target":34962}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d},"target":34963}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d}}}
        \\],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":24,"type":"VEC3","min":[{d},{d},{d}],"max":[{d},{d},{d}]}},
        \\  {{"bufferView":1,"componentType":5126,"count":24,"type":"VEC3"}},
        \\  {{"bufferView":2,"componentType":5126,"count":24,"type":"VEC2"}},
        \\  {{"bufferView":3,"componentType":5123,"count":36,"type":"SCALAR"}}
        \\],
        \\"images":[{{"name":"crate","bufferView":4,"mimeType":"image/png"}}],
        \\"textures":[{{"source":0}}],
        \\"materials":[{{"name":"Crate","pbrMetallicRoughness":{{"baseColorFactor":[1,1,1,1],"baseColorTexture":{{"index":0}},"metallicFactor":0,"roughnessFactor":0.7}}}}],
        \\"meshes":[{{"name":"Cube","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"indices":3,"material":0}}]}}],
        \\"nodes":[{{"name":"Crate","mesh":0,"translation":[{d},{d},{d}]}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{
        bin.items.len,
        normals_offset,
        normals_offset,
        uvs_offset - normals_offset,
        uvs_offset,
        indices_offset - uvs_offset,
        indices_offset,
        image_offset - indices_offset,
        image_offset,
        image.len,
        -hx,
        -hy,
        -hz,
        hx,
        hy,
        hz,
        offset[0],
        offset[1],
        offset[2],
    });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, bin.items);
}

/// One axis-aligned box of `boxesGlb`: its middle and its half extents.
pub const BoxPart = struct { center: [3]f32, half: [3]f32 };

/// **Several boxes as ONE mesh** — one primitive, one node, one flat colour
/// (`color`, linear RGB): a model whose box is wider than any of its parts,
/// the way a tree's canopy and trunk make a box the player can stand inside
/// without the tree being in anyone's way (docs/RENDERING.md → "Fading what is
/// in the way"). Faces wound CCW outward, like `boxGlbAt`.
pub fn boxesGlb(allocator: Allocator, parts: []const BoxPart, color: [3]f32) error{OutOfMemory}![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    var low = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var high = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    var normals: std.ArrayList(u8) = .empty;
    defer normals.deinit(allocator);
    var indices: std.ArrayList(u8) = .empty;
    defer indices.deinit(allocator);
    for (parts, 0..) |part, part_index| {
        const c = part.center;
        const h = part.half;
        const faces = [6]struct { normal: [3]f32, corners: [4][3]f32 }{
            .{ .normal = .{ 0, 0, 1 }, .corners = .{ .{ -h[0], -h[1], h[2] }, .{ h[0], -h[1], h[2] }, .{ h[0], h[1], h[2] }, .{ -h[0], h[1], h[2] } } },
            .{ .normal = .{ 0, 0, -1 }, .corners = .{ .{ h[0], -h[1], -h[2] }, .{ -h[0], -h[1], -h[2] }, .{ -h[0], h[1], -h[2] }, .{ h[0], h[1], -h[2] } } },
            .{ .normal = .{ -1, 0, 0 }, .corners = .{ .{ -h[0], -h[1], -h[2] }, .{ -h[0], -h[1], h[2] }, .{ -h[0], h[1], h[2] }, .{ -h[0], h[1], -h[2] } } },
            .{ .normal = .{ 1, 0, 0 }, .corners = .{ .{ h[0], -h[1], h[2] }, .{ h[0], -h[1], -h[2] }, .{ h[0], h[1], -h[2] }, .{ h[0], h[1], h[2] } } },
            .{ .normal = .{ 0, 1, 0 }, .corners = .{ .{ -h[0], h[1], h[2] }, .{ h[0], h[1], h[2] }, .{ h[0], h[1], -h[2] }, .{ -h[0], h[1], -h[2] } } },
            .{ .normal = .{ 0, -1, 0 }, .corners = .{ .{ -h[0], -h[1], -h[2] }, .{ h[0], -h[1], -h[2] }, .{ h[0], -h[1], h[2] }, .{ -h[0], -h[1], h[2] } } },
        };
        for (faces, 0..) |face, face_index| {
            for (face.corners) |corner| {
                const point = [3]f32{ c[0] + corner[0], c[1] + corner[1], c[2] + corner[2] };
                for (0..3) |axis| {
                    low[axis] = @min(low[axis], point[axis]);
                    high[axis] = @max(high[axis], point[axis]);
                }
                try appendFloats(&bin, allocator, &point);
                try appendFloats(&normals, allocator, &face.normal);
            }
            const base: u16 = @intCast((part_index * 6 + face_index) * 4);
            try appendU16(&indices, allocator, &.{ base, base + 1, base + 2, base, base + 2, base + 3 });
        }
    }
    const vertex_count = parts.len * 24;
    const normals_offset = bin.items.len;
    try bin.appendSlice(allocator, normals.items);
    const indices_offset = bin.items.len;
    try bin.appendSlice(allocator, indices.items);
    while (bin.items.len % 4 != 0) try bin.append(allocator, 0);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[
        \\  {{"buffer":0,"byteOffset":0,"byteLength":{d},"target":34962}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d},"target":34962}},
        \\  {{"buffer":0,"byteOffset":{d},"byteLength":{d},"target":34963}}
        \\],
        \\"accessors":[
        \\  {{"bufferView":0,"componentType":5126,"count":{d},"type":"VEC3","min":[{d},{d},{d}],"max":[{d},{d},{d}]}},
        \\  {{"bufferView":1,"componentType":5126,"count":{d},"type":"VEC3"}},
        \\  {{"bufferView":2,"componentType":5123,"count":{d},"type":"SCALAR"}}
        \\],
        \\"materials":[{{"name":"Flat","pbrMetallicRoughness":{{"baseColorFactor":[{d},{d},{d},1],"metallicFactor":0,"roughnessFactor":0.8}}}}],
        \\"meshes":[{{"name":"Boxes","primitives":[{{"attributes":{{"POSITION":0,"NORMAL":1}},"indices":2,"material":0}}]}}],
        \\"nodes":[{{"name":"Boxes","mesh":0}}],
        \\"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{
        bin.items.len,
        normals_offset,
        normals_offset,
        indices_offset - normals_offset,
        indices_offset,
        indices.items.len,
        vertex_count,
        low[0],
        low[1],
        low[2],
        high[0],
        high[1],
        high[2],
        vertex_count,
        parts.len * 36,
        color[0],
        color[1],
        color[2],
    });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, bin.items);
}

/// Most pieces `fracturedBoxGlb` makes.
pub const max_fracture_pieces: u32 = 32;

/// **A box broken into Voronoi pieces** (docs/PHYSICS.md → "Destruction"):
/// `count` seed points inside a box of `half` extents, each piece the part of
/// the box nearer its seed than any other — the box's six faces clipped by
/// the bisector plane to every other seed, plus the cap each cut leaves. One
/// node per piece (`Piece0`, `Piece1`, …), each with its own flat-shaded mesh
/// and its vertices about its centroid, the node translated there, so the
/// pieces sit in the file where the whole box was. Deterministic in `seed`:
/// what a `Breakable` swaps in for tests, and what the art pipeline's
/// fracture is expected to look like.
pub fn fracturedBoxGlb(allocator: Allocator, half: [3]f32, count: u32, seed: u64) error{OutOfMemory}![]u8 {
    const pieces: usize = @intCast(@min(@max(count, 1), max_fracture_pieces));
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var seeds: [max_fracture_pieces][3]f32 = undefined;
    for (0..pieces) |index| {
        seeds[index] = .{
            (random.float(f32) * 2 - 1) * half[0] * 0.85,
            (random.float(f32) * 2 - 1) * half[1] * 0.85,
            (random.float(f32) * 2 - 1) * half[2] * 0.85,
        };
    }

    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(allocator);
    var views: std.ArrayList(u8) = .empty;
    defer views.deinit(allocator);
    var accessors: std.ArrayList(u8) = .empty;
    defer accessors.deinit(allocator);
    var meshes: std.ArrayList(u8) = .empty;
    defer meshes.deinit(allocator);
    var nodes: std.ArrayList(u8) = .empty;
    defer nodes.deinit(allocator);
    var scene_nodes: std.ArrayList(u8) = .empty;
    defer scene_nodes.deinit(allocator);

    var view_count: usize = 0;
    var accessor_count: usize = 0;
    for (0..pieces) |index| {
        var cell = Polytope.box(half);
        for (0..pieces) |other| {
            if (other == index) continue;
            cell.clip(seeds[index], seeds[other]);
        }
        const centroid = cell.centroid();

        // Flat-shaded triangles: a fan per polygon, vertices about the centroid.
        const positions_offset = bin.items.len;
        var vertex_count: u16 = 0;
        var lowest = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
        var highest = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        for (cell.polygons[0..cell.count]) |polygon| {
            for (polygon.points[0..polygon.count]) |point| {
                const local = [3]f32{ point[0] - centroid[0], point[1] - centroid[1], point[2] - centroid[2] };
                for (0..3) |lane| {
                    lowest[lane] = @min(lowest[lane], local[lane]);
                    highest[lane] = @max(highest[lane], local[lane]);
                }
                try appendFloats(&bin, allocator, &local);
                vertex_count += 1;
            }
        }
        const normals_offset = bin.items.len;
        for (cell.polygons[0..cell.count]) |polygon| {
            const normal = polygon.normal();
            for (0..polygon.count) |_| try appendFloats(&bin, allocator, &normal);
        }
        const indices_offset = bin.items.len;
        var index_count: usize = 0;
        var base: u16 = 0;
        for (cell.polygons[0..cell.count]) |polygon| {
            var corner: u16 = 1;
            while (corner + 1 < polygon.count) : (corner += 1) {
                try appendU16(&bin, allocator, &.{ base, base + corner, base + corner + 1 });
                index_count += 3;
            }
            base += @intCast(polygon.count);
        }
        while (bin.items.len % 4 != 0) try bin.append(allocator, 0);
        const end = bin.items.len;

        const separator: []const u8 = if (index == 0) "" else ",";
        try appendFmt(
            &views,
            allocator,
            "{s}{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34962}},{{\"buffer\":0,\"byteOffset\":{d},\"byteLength\":{d},\"target\":34963}}",
            .{ separator, positions_offset, normals_offset - positions_offset, normals_offset, indices_offset - normals_offset, indices_offset, end - indices_offset },
        );
        try appendFmt(
            &accessors,
            allocator,
            "{s}{{\"bufferView\":{d},\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\",\"min\":[{d},{d},{d}],\"max\":[{d},{d},{d}]}},{{\"bufferView\":{d},\"componentType\":5126,\"count\":{d},\"type\":\"VEC3\"}},{{\"bufferView\":{d},\"componentType\":5123,\"count\":{d},\"type\":\"SCALAR\"}}",
            .{ separator, view_count, vertex_count, lowest[0], lowest[1], lowest[2], highest[0], highest[1], highest[2], view_count + 1, vertex_count, view_count + 2, index_count },
        );
        try appendFmt(
            &meshes,
            allocator,
            "{s}{{\"name\":\"Piece{d}\",\"primitives\":[{{\"attributes\":{{\"POSITION\":{d},\"NORMAL\":{d}}},\"indices\":{d},\"material\":0}}]}}",
            .{ separator, index, accessor_count, accessor_count + 1, accessor_count + 2 },
        );
        try appendFmt(
            &nodes,
            allocator,
            "{s}{{\"name\":\"Piece{d}\",\"mesh\":{d},\"translation\":[{d},{d},{d}]}}",
            .{ separator, index, index, centroid[0], centroid[1], centroid[2] },
        );
        try appendFmt(&scene_nodes, allocator, "{s}{d}", .{ separator, index });
        view_count += 3;
        accessor_count += 3;
    }

    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0","generator":"zigame fixtures"}},
        \\"buffers":[{{"byteLength":{d}}}],
        \\"bufferViews":[{s}],
        \\"accessors":[{s}],
        \\"materials":[{{"name":"Rubble","pbrMetallicRoughness":{{"baseColorFactor":[0.72,0.68,0.62,1],"metallicFactor":0,"roughnessFactor":0.9}}}}],
        \\"meshes":[{s}],
        \\"nodes":[{s}],
        \\"scenes":[{{"nodes":[{s}]}}],"scene":0}}
    , .{ bin.items.len, views.items, accessors.items, meshes.items, nodes.items, scene_nodes.items });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, bin.items);
}

/// Format onto a byte list (this master's `ArrayList` has no writer).
fn appendFmt(list: *std.ArrayList(u8), allocator: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(text);
    try list.appendSlice(allocator, text);
}

/// A convex polygon of a piece, counter-clockwise seen from outside.
const Polygon = struct {
    points: [48][3]f32 = undefined,
    count: usize = 0,

    fn normal(self: *const Polygon) [3]f32 {
        // Newell's method: robust for a polygon that a clip left thin.
        var sum = [3]f32{ 0, 0, 0 };
        for (0..self.count) |index| {
            const current = self.points[index];
            const next = self.points[(index + 1) % self.count];
            sum[0] += (current[1] - next[1]) * (current[2] + next[2]);
            sum[1] += (current[2] - next[2]) * (current[0] + next[0]);
            sum[2] += (current[0] - next[0]) * (current[1] + next[1]);
        }
        const size = @sqrt(sum[0] * sum[0] + sum[1] * sum[1] + sum[2] * sum[2]);
        if (!(size > 1.0e-9)) return .{ 0, 1, 0 };
        return .{ sum[0] / size, sum[1] / size, sum[2] / size };
    }
};

/// A convex cell: the box's faces after every clip, plus a cap per cut.
const Polytope = struct {
    polygons: [40]Polygon = undefined,
    count: usize = 0,

    fn box(half: [3]f32) Polytope {
        const hx = half[0];
        const hy = half[1];
        const hz = half[2];
        const faces = [6][4][3]f32{
            .{ .{ -hx, -hy, hz }, .{ hx, -hy, hz }, .{ hx, hy, hz }, .{ -hx, hy, hz } },
            .{ .{ hx, -hy, -hz }, .{ -hx, -hy, -hz }, .{ -hx, hy, -hz }, .{ hx, hy, -hz } },
            .{ .{ -hx, -hy, -hz }, .{ -hx, -hy, hz }, .{ -hx, hy, hz }, .{ -hx, hy, -hz } },
            .{ .{ hx, -hy, hz }, .{ hx, -hy, -hz }, .{ hx, hy, -hz }, .{ hx, hy, hz } },
            .{ .{ -hx, hy, hz }, .{ hx, hy, hz }, .{ hx, hy, -hz }, .{ -hx, hy, -hz } },
            .{ .{ -hx, -hy, -hz }, .{ hx, -hy, -hz }, .{ hx, -hy, hz }, .{ -hx, -hy, hz } },
        };
        var self = Polytope{};
        for (faces) |face| {
            var polygon = Polygon{};
            for (face) |corner| {
                polygon.points[polygon.count] = corner;
                polygon.count += 1;
            }
            self.polygons[self.count] = polygon;
            self.count += 1;
        }
        return self;
    }

    /// Keep the half nearer `keep` than `other`: clip every polygon by the
    /// bisector plane and add the cap the cut leaves.
    fn clip(self: *Polytope, keep: [3]f32, other: [3]f32) void {
        const middle = [3]f32{ (keep[0] + other[0]) * 0.5, (keep[1] + other[1]) * 0.5, (keep[2] + other[2]) * 0.5 };
        var normal = [3]f32{ other[0] - keep[0], other[1] - keep[1], other[2] - keep[2] };
        const size = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        if (!(size > 1.0e-6)) return;
        normal = .{ normal[0] / size, normal[1] / size, normal[2] / size };

        var cap = Polygon{};
        var kept: usize = 0;
        for (0..self.count) |index| {
            const polygon = self.polygons[index];
            var clipped = Polygon{};
            for (0..polygon.count) |corner| {
                const from = polygon.points[corner];
                const to = polygon.points[(corner + 1) % polygon.count];
                const from_side = side(from, middle, normal);
                const to_side = side(to, middle, normal);
                if (from_side <= 0) {
                    clipped.points[clipped.count] = from;
                    clipped.count += 1;
                }
                if ((from_side <= 0) != (to_side <= 0)) {
                    const t = from_side / (from_side - to_side);
                    const cut = [3]f32{ from[0] + t * (to[0] - from[0]), from[1] + t * (to[1] - from[1]), from[2] + t * (to[2] - from[2]) };
                    clipped.points[clipped.count] = cut;
                    clipped.count += 1;
                    addUnique(&cap, cut);
                }
            }
            if (clipped.count >= 3) {
                self.polygons[kept] = clipped;
                kept += 1;
            }
        }
        self.count = kept;
        if (cap.count >= 3 and self.count < self.polygons.len) {
            orderAround(&cap, normal);
            self.polygons[self.count] = cap;
            self.count += 1;
        }
    }

    fn centroid(self: *const Polytope) [3]f32 {
        var sum = [3]f32{ 0, 0, 0 };
        var total: f32 = 0;
        for (self.polygons[0..self.count]) |polygon| {
            for (polygon.points[0..polygon.count]) |point| {
                sum[0] += point[0];
                sum[1] += point[1];
                sum[2] += point[2];
                total += 1;
            }
        }
        if (total == 0) return .{ 0, 0, 0 };
        return .{ sum[0] / total, sum[1] / total, sum[2] / total };
    }

    fn side(point: [3]f32, middle: [3]f32, normal: [3]f32) f32 {
        return (point[0] - middle[0]) * normal[0] + (point[1] - middle[1]) * normal[1] + (point[2] - middle[2]) * normal[2];
    }

    fn addUnique(cap: *Polygon, point: [3]f32) void {
        for (cap.points[0..cap.count]) |existing| {
            const dx = existing[0] - point[0];
            const dy = existing[1] - point[1];
            const dz = existing[2] - point[2];
            if (dx * dx + dy * dy + dz * dz < 1.0e-8) return;
        }
        if (cap.count == cap.points.len) return;
        cap.points[cap.count] = point;
        cap.count += 1;
    }

    /// Order a cap's points counter-clockwise about `normal` (its outward
    /// side), by angle around their centre.
    fn orderAround(cap: *Polygon, normal: [3]f32) void {
        var centre = [3]f32{ 0, 0, 0 };
        for (cap.points[0..cap.count]) |point| {
            centre[0] += point[0] / @as(f32, @floatFromInt(cap.count));
            centre[1] += point[1] / @as(f32, @floatFromInt(cap.count));
            centre[2] += point[2] / @as(f32, @floatFromInt(cap.count));
        }
        const helper: [3]f32 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        var u = [3]f32{
            helper[1] * normal[2] - helper[2] * normal[1],
            helper[2] * normal[0] - helper[0] * normal[2],
            helper[0] * normal[1] - helper[1] * normal[0],
        };
        const u_size = @sqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]);
        u = .{ u[0] / u_size, u[1] / u_size, u[2] / u_size };
        const v = [3]f32{
            normal[1] * u[2] - normal[2] * u[1],
            normal[2] * u[0] - normal[0] * u[2],
            normal[0] * u[1] - normal[1] * u[0],
        };
        var angles: [48]f32 = undefined;
        for (cap.points[0..cap.count], 0..) |point, index| {
            const offset = [3]f32{ point[0] - centre[0], point[1] - centre[1], point[2] - centre[2] };
            const along_u = offset[0] * u[0] + offset[1] * u[1] + offset[2] * u[2];
            const along_v = offset[0] * v[0] + offset[1] * v[1] + offset[2] * v[2];
            angles[index] = std.math.atan2(along_v, along_u);
        }
        // Insertion sort by angle: a handful of points.
        var index: usize = 1;
        while (index < cap.count) : (index += 1) {
            var slot = index;
            while (slot > 0 and angles[slot - 1] > angles[slot]) : (slot -= 1) {
                std.mem.swap(f32, &angles[slot - 1], &angles[slot]);
                std.mem.swap([3]f32, &cap.points[slot - 1], &cap.points[slot]);
            }
        }
    }
};

fn buildWall(allocator: Allocator) anyerror![]u8 {
    return fracturedBoxGlb(allocator, .{ 1, 1, 0.15 }, 8, 7);
}

/// A `cells × cells` checkerboard, `cell_px` pixels per cell, alternating
/// `first` and `second` (RGBA8), encoded as a PNG.
pub fn checkerPng(allocator: Allocator, cells: u32, cell_px: u32, first: [4]u8, second: [4]u8) (error{OutOfMemory} || png.EncodeError)![]u8 {
    const side = cells * cell_px;
    const pixels = try allocator.alloc(u8, @as(usize, side) * side * 4);
    defer allocator.free(pixels);
    for (0..side) |row| {
        for (0..side) |col| {
            const odd = ((row / cell_px) + (col / cell_px)) % 2 == 1;
            const color = if (odd) second else first;
            @memcpy(pixels[(row * side + col) * 4 ..][0..4], &color);
        }
    }
    return png.encodeRgba(allocator, side, side, pixels);
}

/// One sample file `zig build fixtures` writes.
pub const Sample = struct {
    name: []const u8,
    build: *const fn (allocator: Allocator) anyerror![]u8,
};

fn buildChecker(allocator: Allocator) anyerror![]u8 {
    return checkerPng(allocator, 4, 16, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
}

fn buildCube(allocator: Allocator) anyerror![]u8 {
    return cubeGlb(allocator);
}

fn buildTwoNodes(allocator: Allocator) anyerror![]u8 {
    return twoNodeGltf(allocator);
}

fn buildTriangle(allocator: Allocator) anyerror![]u8 {
    return triangleGltf(allocator);
}

/// The sample set: a textured crate, a 4×4 checker, the two-node and triangle files.
/// A `width × width/2` Radiance panorama for an `Environment` HDRI sky
/// (docs/RENDERING.md → "Environment"): a deep blue zenith over a warm
/// horizon band, a dark ground, and a small sun ahead and to the right at
/// about 12° — radiance up to 40, so the reflections and the light it throws
/// have something brighter than white in them. Deterministic.
pub fn skyHdr(allocator: Allocator, width: u32) ![]u8 {
    const hdr = @import("../image/hdr.zig");
    const height = width / 2;
    const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
    defer allocator.free(rgb);
    const sun = [3]f32{ 0.55, 0.21, -0.81 };
    for (0..height) |row| {
        const v = (@as(f32, @floatFromInt(row)) + 0.5) / @as(f32, @floatFromInt(height));
        const theta = v * std.math.pi;
        for (0..width) |column| {
            const u = (@as(f32, @floatFromInt(column)) + 0.5) / @as(f32, @floatFromInt(width));
            const phi = (u - 0.5) * 2.0 * std.math.pi;
            const direction = [3]f32{ @sin(theta) * @sin(phi), @cos(theta), -@sin(theta) * @cos(phi) };
            const up = direction[1];
            var color: [3]f32 = if (up >= 0) blk: {
                const blend = @sqrt(up);
                break :blk .{ 0.9 + (0.08 - 0.9) * blend, 0.45 + (0.14 - 0.45) * blend, 0.25 + (0.45 - 0.25) * blend };
            } else .{ 0.05, 0.045, 0.04 };
            const facing = direction[0] * sun[0] + direction[1] * sun[1] + direction[2] * sun[2];
            if (facing > 0.9994) color = .{ 40, 34, 26 };
            @memcpy(rgb[(row * width + column) * 3 ..][0..3], &color);
        }
    }
    return hdr.encode(allocator, width, height, rgb, .rle);
}

fn buildSky(allocator: Allocator) anyerror![]u8 {
    return skyHdr(allocator, 512);
}

fn buildWalker(allocator: Allocator) anyerror![]u8 {
    return @import("anim_fixtures.zig").walkerGlb(allocator);
}

fn buildMorph(allocator: Allocator) anyerror![]u8 {
    return @import("anim_fixtures.zig").morphGlb(allocator);
}

fn buildFace(allocator: Allocator) anyerror![]u8 {
    return @import("face_fixture.zig").glb(allocator, .{ .detail = 40, .band = true, .speaks = 149 });
}

pub const samples = [_]Sample{
    .{ .name = "cube.glb", .build = buildCube },
    .{ .name = "checker.png", .build = buildChecker },
    .{ .name = "two_nodes.gltf", .build = buildTwoNodes },
    .{ .name = "triangle.gltf", .build = buildTriangle },
    .{ .name = "sky.hdr", .build = buildSky },
    // A one-legged rig with Idle/Walk/Run clips (docs/RENDERING.md →
    // "Animation"): root motion, cross-fades, blend trees and foot IK.
    .{ .name = "walker.glb", .build = buildWalker },
    // A quad with two morph targets and a clip animating their weights.
    .{ .name = "morph.glb", .build = buildMorph },
    // A head with 200 named shapes, a clip that moves the 150th and one that
    // turns its neck (docs/RENDERING.md → "Morph targets").
    .{ .name = "face.glb", .build = buildFace },
    // A 2 x 2 x 0.3 m wall in eight Voronoi pieces, for a `Breakable`
    // (docs/PHYSICS.md → "Destruction").
    .{ .name = "wall.glb", .build = buildWall },
};

test {
    _ = @import("gltf_tests.zig");
    _ = @import("anim_fixtures.zig");
}
