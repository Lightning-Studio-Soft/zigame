//! A mesh packed for rays (`gpu/trace_mesh.zig`), without a device: a ray meets
//! the triangle that trying every one of them meets, the normals and texture
//! coordinates come back out, and a damaged mesh loses its bad triangles only.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const glow_share = @import("glow_share.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_mesh = @import("trace_mesh.zig");

const testing = std.testing;
const Vertex = mesh_mod.Vertex;

fn randomIn(random: std.Random, reach: f32) f32 {
    return (random.float(f32) * 2 - 1) * reach;
}

/// The nearest triangle by trying them all.
fn nearestOfAll(mesh: *const trace_mesh.TraceMesh, ray: trace_bvh.Ray) ?trace_mesh.Hit {
    var nearest: ?trace_mesh.Hit = null;
    for (mesh.shapes(), 0..) |*shape, triangle| {
        var hit = trace_mesh.meets(shape, ray, if (nearest) |found| found.at else std.math.floatMax(f32)) orelse continue;
        hit.triangle = @intCast(triangle);
        nearest = hit;
    }
    return nearest;
}

test "a ray meets the same triangle through a mesh's tree as by trying them all" {
    var generator: std.Random.DefaultPrng = .init(0x6d657368);
    const random = generator.random();
    const allocator = testing.allocator;
    var shapes = [_]mesh_mod.Mesh{
        try cube_mesh.cube(allocator),
        try sphere_mesh.sphere(allocator, 0.5, 24, 16),
        try torus_mesh.torus(allocator, 0.5, 0.2, 32, 16),
    };
    defer for (&shapes) |*mesh| mesh.deinit();
    for (&shapes) |*mesh| {
        var traced = try trace_mesh.build(allocator, .{ .vertices = mesh.vertices, .indices = mesh.indices });
        defer traced.deinit(allocator);
        try testing.expect(traced.stack <= trace_bvh.stack_size / 2);
        var met: usize = 0;
        for (0..400) |_| {
            const from = [3]f32{ randomIn(random, 1.5), randomIn(random, 1.5), randomIn(random, 1.5) };
            const towards = [3]f32{ randomIn(random, 0.4), randomIn(random, 0.4), randomIn(random, 0.4) };
            const ray: trace_bvh.Ray = .{ .origin = from, .direction = .{ towards[0] - from[0], towards[1] - from[1], towards[2] - from[2] } };
            const expected = nearestOfAll(&traced, ray);
            const found = traced.trace(ray, std.math.floatMax(f32), false);
            try testing.expectEqual(expected == null, found == null);
            try testing.expectEqual(expected == null, traced.trace(ray, std.math.floatMax(f32), true) == null);
            const hit = found orelse continue;
            met += 1;
            // Two triangles share an edge: the distance is the answer, not the number.
            try testing.expectApproxEqRel(expected.?.at, hit.at, 1e-5);
            // The front of a closed mesh is met from outside, its back from inside.
            const reach = @max(@abs(from[0]), @abs(from[1]), @abs(from[2]));
            if (mesh == &shapes[0] and reach > 0.51) try testing.expect(!hit.behind);
            if (mesh == &shapes[0] and reach < 0.49) try testing.expect(hit.behind);
        }
        try testing.expect(met > 100);
    }
}

test "a normal survives being packed into 32 bits" {
    var generator: std.Random.DefaultPrng = .init(3);
    const random = generator.random();
    for (0..500) |number| {
        var normal = [3]f32{ randomIn(random, 1), randomIn(random, 1), randomIn(random, 1) };
        if (number < 6) {
            normal = .{ 0, 0, 0 };
            normal[number / 2] = if (number % 2 == 0) 1 else -1;
        }
        const size = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        const back = trace_mesh.unpackNormal(trace_mesh.packNormal(normal));
        for (normal, back) |lane, returned| try testing.expectApproxEqAbs(lane / size, returned, 1.0e-4);
    }
}

test "a look keeps its texture coordinates and the mean of its colours" {
    const vertices = [_]Vertex{
        .{ .px = 0, .py = 0, .pz = 0, .nx = 0, .ny = 1, .nz = 0, .u = -3, .v = 0.25 },
        .{ .px = 1, .py = 0, .pz = 0, .nx = 0, .ny = 1, .nz = 0, .u = 5, .v = 0.5 },
        .{ .px = 0, .py = 0, .pz = 1, .nx = 0, .ny = 1, .nz = 0, .u = 1, .v = 1.25 },
    };
    const paint = [_][4]u8{ .{ 255, 0, 30, 255 }, .{ 0, 0, 60, 255 }, .{ 0, 90, 90, 255 } };
    var traced = try trace_mesh.build(testing.allocator, .{ .vertices = &vertices, .indices = &.{ 0, 1, 2 }, .paint = &paint });
    defer traced.deinit(testing.allocator);
    const look = traced.looks()[0];
    // The triangle faces down as given and its normals up, so two corners swap.
    const order = [3]usize{ 0, 2, 1 };
    for (look.uv, order) |share, corner| {
        const across = traced.uv_box.lo[0] + @as(f32, @floatFromInt(share & 0xffff)) / 65535.0 * traced.uv_box.size[0];
        const down = traced.uv_box.lo[1] + @as(f32, @floatFromInt(share >> 16)) / 65535.0 * traced.uv_box.size[1];
        try testing.expectApproxEqAbs(vertices[corner].u, across, 2.0e-4);
        try testing.expectApproxEqAbs(vertices[corner].v, down, 2.0e-5);
    }
    try testing.expectEqual(@as(u32, 85 | 30 << 8 | 60 << 16 | 255 << 24), look.paint);
    // Seen from above, the side the normals point to.
    const above = traced.trace(.{ .origin = .{ 0.2, 3, 0.2 }, .direction = .{ 0, -1, 0 } }, 100, false).?;
    try testing.expect(!above.behind);
    try testing.expectApproxEqAbs(@as(f32, 3), above.at, 1e-5);
    try testing.expect(traced.trace(.{ .origin = .{ 0.2, -3, 0.2 }, .direction = .{ 0, 1, 0 } }, 100, false).?.behind);
}

fn isClosed(vertices: []const Vertex, indices: []const u32) !bool {
    var traced = try trace_mesh.build(testing.allocator, .{ .vertices = vertices, .indices = indices });
    defer traced.deinit(testing.allocator);
    return traced.closed;
}

test "a mesh is closed when its sides look outward around something, a sheet and a room seen from within are not" {
    const allocator = testing.allocator;
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    var ball = try sphere_mesh.sphere(allocator, 0.5, 24, 16);
    defer ball.deinit();
    var ring = try torus_mesh.torus(allocator, 0.5, 0.2, 32, 16);
    defer ring.deinit();
    var sheet = try plane_mesh.plane(allocator, 4);
    defer sheet.deinit();
    for ([_]*const mesh_mod.Mesh{ &cube, &ball, &ring }) |mesh| try testing.expect(try isClosed(mesh.vertices, mesh.indices));
    try testing.expect(!try isClosed(sheet.vertices, sheet.indices));

    // A crate whose maker left out the side it stands on.
    var kept: [36]u32 = undefined;
    var count: usize = 0;
    for (0..cube.indices.len / 3) |triangle| {
        const corners = cube.indices[triangle * 3 ..][0..3];
        if (cube.vertices[corners[0]].ny < -0.5) continue;
        @memcpy(kept[count..][0..3], corners);
        count += 3;
    }
    try testing.expectEqual(30, count);
    try testing.expect(try isClosed(cube.vertices, kept[0..count]));

    // The same cube as a room, a wall painted on both sides, and a corner of a tent.
    var room: [24]Vertex = undefined;
    @memcpy(&room, cube.vertices);
    for (&room) |*corner| {
        for ([_]*f32{ &corner.nx, &corner.ny, &corner.nz }) |lane| lane.* = -lane.*;
    }
    try testing.expect(!try isClosed(&room, cube.indices));
    var both: [8]Vertex = undefined;
    @memcpy(both[0..4], sheet.vertices);
    @memcpy(both[4..8], sheet.vertices);
    for (both[4..]) |*corner| corner.ny = -corner.ny;
    try testing.expect(!try isClosed(&both, &.{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 }));
    const corner = [3]Vertex{
        .{ .px = 1, .py = 0, .pz = 0, .nx = 1, .ny = 1, .nz = 1, .u = 0, .v = 0 },
        .{ .px = 0, .py = 1, .pz = 0, .nx = 1, .ny = 1, .nz = 1, .u = 0, .v = 0 },
        .{ .px = 0, .py = 0, .pz = 1, .nx = 1, .ny = 1, .nz = 1, .u = 0, .v = 0 },
    };
    try testing.expect(!try isClosed(&corner, &.{ 0, 1, 2 }));
}

test "a damaged mesh loses its bad triangles and nothing else" {
    const nan = std.math.nan(f32);
    var vertices: [6]Vertex = undefined;
    for (&vertices, [_][3]f32{ .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 0 }, .{ nan, 0, 0 }, .{ 0, std.math.inf(f32), 0 }, .{ 0, 0, 2 } }) |*vertex, at| {
        vertex.* = .{ .px = at[0], .py = at[1], .pz = at[2], .nx = 0, .ny = 0, .nz = 0, .u = nan, .v = 0 };
    }
    const indices = [_]u32{
        0, 1, 2, // the good one
        0, 1, 3, // no number
        0, 4, 2, // endless
        0, 1, 5, // no area
        0, 1,             6, // no such vertex
        7, 4_000_000_000, 0,
        1, 2, // not a triangle at all
    };
    var traced = try trace_mesh.build(testing.allocator, .{ .vertices = &vertices, .indices = &indices });
    defer traced.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 1), traced.triangles);
    // No normals in the file: the triangle's own.
    const normal = trace_mesh.unpackNormal(traced.shapes()[0].normal_a);
    try testing.expectApproxEqAbs(@as(f32, 1), normal[1], 1e-4);

    var empty = try trace_mesh.build(testing.allocator, .{ .vertices = &vertices, .indices = indices[3..9] });
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), empty.triangles);
    try testing.expectEqual(@as(?trace_mesh.Hit, null), empty.trace(.{ .origin = .{ 0, 1, 0 }, .direction = .{ 0, -1, 0 } }, 10, false));
}

test "places marked on a mesh are spread evenly over it, each with its own texture coordinates" {
    const allocator = testing.allocator;
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    var traced = try trace_mesh.build(allocator, .{ .vertices = cube.vertices, .indices = cube.indices });
    defer traced.deinit(allocator);
    var marks: [1200]glow_share.Mark = undefined;
    try testing.expectApproxEqAbs(@as(f32, 6), traced.mark(&marks), 1e-4);
    var sides: [6]usize = @splat(0);
    // How many are in each ninth of a side's picture.
    var ninths: [9]usize = @splat(0);
    for (marks) |mark| {
        for (mark.at, mark.outward, 0..) |at, outward, axis| {
            if (@abs(outward) < 0.5) continue;
            try testing.expectApproxEqAbs(outward * 0.5, at, 1e-4);
            sides[axis * 2 + @intFromBool(outward > 0)] += 1;
        }
        for (mark.uv) |along| try testing.expect(along >= 0 and along <= 1);
        ninths[@as(usize, @intFromFloat(@min(mark.uv[0] * 3, 2))) * 3 + @as(usize, @intFromFloat(@min(mark.uv[1] * 3, 2)))] += 1;
    }
    for (sides) |count| try testing.expect(count >= 199 and count <= 201);
    for (ninths) |count| try testing.expect(count > 110 and count < 160);
    var again: [1200]glow_share.Mark = undefined;
    _ = traced.mark(&again);
    try testing.expectEqual(marks, again);
    // Nothing to mark.
    var none = try trace_mesh.build(allocator, .{ .vertices = cube.vertices, .indices = &.{} });
    defer none.deinit(allocator);
    try testing.expectEqual(@as(f32, 0), none.mark(&again));
}
