//! What is said of the triangles at a border (docs/PHYSICS.md → "Streamed
//! terrain chunks"): which corners are on it, how far the ground bends there, and
//! that of two meshes that share a border at least one keeps every hit on it.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const ground_border = @import("ground_border.zig");

const Mark = ground_border.Mark;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Vertex = extern struct { px: f32, py: f32, pz: f32, nx: f32 = 0, ny: f32 = 1, nz: f32 = 0 };

/// Ground of quads a metre wide from (`from`, 0): its height falls away from
/// x = 0 to both sides by `fall` metres a metre, and at x = 0 its normal is that
/// of both.
fn Roof(comptime columns: usize, comptime rows: usize) type {
    return struct {
        vertices: [(columns + 1) * (rows + 1)]Vertex,
        indices: [columns * rows * 6]u32,

        fn init(from: f32, fall: f32) @This() {
            var out: @This() = undefined;
            const long = @sqrt(1 + fall * fall);
            for (0..rows + 1) |row| for (0..columns + 1) |column| {
                const x = from + @as(f32, @floatFromInt(column));
                out.vertices[row * (columns + 1) + column] = .{
                    .px = x,
                    .py = -@abs(x) * fall,
                    .pz = @floatFromInt(row),
                    .nx = if (x == 0) 0 else std.math.sign(x) * fall / long,
                    .ny = if (x == 0) 1 else 1 / long,
                };
            };
            var count: usize = 0;
            for (0..rows) |row| for (0..columns) |column| {
                const near: u32 = @intCast(row * (columns + 1) + column);
                const below: u32 = @intCast(near + columns + 1);
                out.indices[count..][0..6].* = .{ near, below, below + 1, near, below + 1, near + 1 };
                count += 6;
            };
            return out;
        }
    };
}

test "ground_border: corners on an edge with one triangle are marked, and no others" {
    const ground = Roof(4, 4).init(-8, 0);
    const marks = try ground_border.marksOf(Vertex, allocator, &ground.vertices, &ground.indices);
    defer allocator.free(marks);
    for (marks, 0..) |mark, number| {
        try expectEqual(ground_border.Bend.none, mark.bend);
        for (ground.indices[number * 3 ..][0..3], 0..) |corner, side| {
            const vertex = ground.vertices[corner];
            const on_border = vertex.px == -8 or vertex.px == -4 or vertex.pz == 0 or vertex.pz == 4;
            try expectEqual(on_border, mark.corners & (@as(u3, 1) << @intCast(side)) != 0);
        }
    }
    const nothing = try ground_border.marksOf(Vertex, allocator, &.{}, &.{});
    defer allocator.free(nothing);
    try expectEqual(@as(usize, 0), nothing.len);
}

test "ground_border: a mark says how far the ground bends down at the border, and nothing of one it bends up at" {
    // From the ground to the slant in the middle: half the angle of the roof.
    for ([_]f32{ 0, 0.4, 2, 7, 20, -7 }, [_]ground_border.Bend{ .none, .none, .slight, .some, .ridge, .none }) |degrees, wanted| {
        const ground = Roof(3, 3).init(-3, @tan(std.math.degreesToRadians(degrees)));
        const marks = try ground_border.marksOf(Vertex, allocator, &ground.vertices, &ground.indices);
        defer allocator.free(marks);
        var seen: usize = 0;
        for (marks, 0..) |mark, number| {
            var on_top: usize = 0;
            var elsewhere: usize = 0;
            for (ground.indices[number * 3 ..][0..3]) |corner| {
                const vertex = ground.vertices[corner];
                on_top += @intFromBool(vertex.px == 0);
                elsewhere += @intFromBool(vertex.pz == 0 or vertex.pz == 3);
            }
            if (on_top != 2 or elsewhere != 0) continue;
            seen += 1;
            errdefer std.debug.print("a roof of {d} degrees a side is said to bend {any}\n", .{ degrees, mark });
            try expectEqual(wanted, mark.bend);
        }
        try expect(seen > 0);
    }
}

test "ground_border: a ball let down anywhere along a ridge two meshes meet at is held by it" {
    // The hit on the ridge is on neither mesh's face, so each could leave it to the
    // other.
    for ([_]f32{ 0, 0.3, 0.6, 1.2, 2.4, 2.9, 3.1, 5, 8.9, 9.1, 15, 40 }) |degrees| {
        const world = try physics.PhysicsWorld.create(allocator);
        defer world.destroy();
        const fall = @tan(std.math.degreesToRadians(degrees));
        for ([_]f32{ -6, 0 }, 1..) |from, key| {
            const ground = Roof(6, 14).init(from, fall);
            const marks = try ground_border.marksOf(Vertex, allocator, &ground.vertices, &ground.indices);
            defer allocator.free(marks);
            const mesh = try physics.GroundMesh.build(Vertex, &ground.vertices, &ground.indices, marks);
            defer mesh.release();
            try world.setGroundMesh(key, 900, mesh, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
        }
        var scene = World.init(allocator);
        defer scene.deinit();
        var balls: [21]u32 = undefined;
        for (&balls, 0..) |*ball, index| {
            // One of them exactly over it, all of them apart from each other: some
            // on a row of corners, some between two.
            const off = @as(f32, @floatFromInt(index)) - 10;
            ball.* = try scene.createEntity();
            try scene.setComponent(ball.*, components.Transform, .{ .position = math.vec3(off * 0.004, 0.26, 7 + off * 0.625) });
            try scene.setComponent(ball.*, components.RigidBody, .{ .motion = .dynamic, .friction = 1, .angular_damping = 1 });
            try scene.setComponent(ball.*, components.Collider, .{ .shape = .sphere, .radius = 0.25 });
        }
        for (0..90) |_| {
            world.sync(&scene);
            world.step(physics.fixed_dt);
            world.writeBack(&scene);
            for (balls) |ball| {
                const place = scene.getComponent(ball, components.Transform).?.position;
                if (@abs(place[0]) > 5 or place[2] < 0.5 or place[2] > 13.5) continue;
                // How far its middle is from the roof: from the side it is over, or
                // from the ridge when it is over neither.
                const long = @sqrt(1 + fall * fall);
                var nearest: f32 = @sqrt(place[0] * place[0] + place[1] * place[1]);
                for ([_]f32{ -1, 1 }) |to| {
                    const along = (place[0] * to - place[1] * fall) / long;
                    if (along >= 0) nearest = @min(nearest, (place[1] + place[0] * to * fall) / long);
                }
                errdefer std.debug.print("a ball at {any} is {d} m from a roof of {d} degrees a side\n", .{ place, nearest, degrees });
                try expect(nearest > 0.25 - 0.03);
            }
        }
    }
}
