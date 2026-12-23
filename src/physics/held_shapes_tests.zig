//! What the physics keeps of the models bodies are shaped from: every file
//! once, with its triangles, and nothing of one that is gone.
const std = @import("std");
const held_shapes = @import("held_shapes.zig");
const physics = @import("physics.zig");
const fixtures = @import("../assets/fixtures.zig");
const components = @import("../components/mod.zig");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const allocator = std.testing.allocator;

fn stand(world: *World, shape: components.ColliderShape, mesh: []const u8, x: f32) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{ .position = math.vec3(x, 0, 0) });
    try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
    var collider = components.Collider{ .shape = shape };
    @memcpy(collider.mesh[0..mesh.len], mesh);
    collider.mesh_len = @intCast(mesh.len);
    try world.setComponent(entity, components.Collider, collider);
}

fn find(rows: []const held_shapes.HeldShape, file: []const u8) ?held_shapes.HeldShape {
    for (rows) |row| if (std.mem.eql(u8, row.file, file)) return row;
    return null;
}

test "every model a body is shaped from is counted once, by its file, and goes when it is dropped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "assets");
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/cube.glb", .data = cube });
    var boxes: [300]fixtures.BoxPart = undefined;
    for (&boxes, 0..) |*box, index| box.* = .{ .center = .{ @floatFromInt(index), 0, 0 }, .half = .{ 0.4, 0.4, 0.4 } };
    const rock = try fixtures.boxesGlb(allocator, &boxes, .{ 0.5, 0.5, 0.5 });
    defer allocator.free(rock);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/rock.glb", .data = rock });

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const simulation = try physics.PhysicsWorld.createForProject(allocator, root);
    defer simulation.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    try testing.expectEqual(0, (try held_shapes.collect(arena.allocator(), simulation)).len);
    const before = held_shapes.heapBytes().?;

    try stand(&world, .convex, "assets/cube.glb", 0);
    try stand(&world, .mesh, "assets/rock.glb", 10);
    try stand(&world, .mesh, "assets/rock.glb", 500);
    simulation.sync(&world);
    const rows = try held_shapes.collect(arena.allocator(), simulation);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(12, find(rows, "assets/cube.glb").?.triangles);
    const rock_row = find(rows, "assets/rock.glb").?;
    try testing.expectEqual(300 * 12, rock_row.triangles);
    // Its points and corners once, though two bodies stand on them.
    try testing.expectEqual(300 * (24 * @sizeOf([3]f32) + 36 * @sizeOf(u32)), rock_row.read_bytes);
    // And the tree Jolt looks a triangle up in, which is Jolt's.
    try testing.expect(rock_row.made_bytes > 300 * 12);
    try testing.expect(held_shapes.heapBytes().? - before > rock_row.made_bytes);

    simulation.invalidateAsset("assets/rock.glb");
    const after = try held_shapes.collect(arena.allocator(), simulation);
    try testing.expect(find(after, "assets/rock.glb") == null);
    try testing.expect(find(after, "assets/cube.glb") != null);
}

test "a heap the engine underneath was not given by us is not known, and not called empty" {
    // With no world there is nothing, whoever's heap comes next.
    try testing.expectEqual(@as(?u64, 0), held_shapes.heapBytes());
    try zphy.init(allocator, .{ .num_threads = 0 });
    defer zphy.deinit();
    try testing.expectEqual(null, held_shapes.heapBytes());
}
