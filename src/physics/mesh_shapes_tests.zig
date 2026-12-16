//! `physics/mesh_shapes.zig`: collision geometry from a glTF file lines up with
//! what the renderer draws from the same file — its node transforms, and the
//! model keys of its import sidecar (docs/ASSETS.md → "Import settings",
//! docs/PHYSICS.md → "`mesh` and `convex`").
const std = @import("std");
const mesh_shapes = @import("mesh_shapes.zig");
const physics = @import("physics.zig");
const fixtures = @import("../assets/fixtures.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// A project directory holding `assets/cube.glb` and `assets/two_nodes.gltf`.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = blocking_io.io();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        try tmp.dir.createDirPath(io, "assets");
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/cube.glb", .data = cube });
        const two = try fixtures.twoNodeGltf(allocator);
        defer allocator.free(two);
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/two_nodes.gltf", .data = two });
        return .{ .tmp = tmp, .root = root };
    }

    fn write(self: *Project, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }

    fn deinit(self: *Project) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

const Box = struct { min: [3]f32, max: [3]f32 };

fn boxOf(geometry: *const mesh_shapes.Geometry) Box {
    var box = Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (geometry.positions) |point| {
        for (0..3) |axis| {
            box.min[axis] = @min(box.min[axis], point[axis]);
            box.max[axis] = @max(box.max[axis], point[axis]);
        }
    }
    return box;
}

fn expectBox(geometry: *const mesh_shapes.Geometry, min: [3]f32, max: [3]f32) !void {
    const box = boxOf(geometry);
    for (0..3) |axis| {
        try expectApproxEqAbs(min[axis], box.min[axis], 1e-5);
        try expectApproxEqAbs(max[axis], box.max[axis], 1e-5);
    }
}

test "a collider mesh path that leaves the project is refused, not read" {
    // `Collider.mesh` is a string a scene file wrote; the physics world read it
    // joined to the project with no check, so `../x.glb` loaded a model from
    // NEXT TO the project (docs/ASSETS.md -> "External files").
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.glb", .data = cube });
    try tmp.dir.createDirPath(io, "proj/assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/assets/cube.glb", .data = cube });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);

    var cache = mesh_shapes.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(root);
    try expect(cache.get("assets/cube.glb") != null);
    for ([_][]const u8{ "../outside.glb", "assets/../../outside.glb", "..\\outside.glb" }) |spec| {
        if (cache.get(spec) != null) {
            std.debug.print("\nthe collider mesh \"{s}\" was read from outside the project\n", .{spec});
            return error.TestExpectedEqual;
        }
    }
}

test "a collider from an offset node lines up with where the node draws it" {
    var project = try Project.init();
    defer project.deinit();
    var cache = mesh_shapes.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(project.root);

    // `Left` is the triangle moved -1 on X; `Right` is it doubled and moved +1
    // (fixtures.twoNodeGltf). The renderer draws them at x -1..0 and 1..3.
    const left = cache.get("assets/two_nodes.gltf#Left") orelse return error.NoGeometry;
    try expectBox(left, .{ -1, 0, 0 }, .{ 0, 1, 0 });
    const right = cache.get("assets/two_nodes.gltf#Right") orelse return error.NoGeometry;
    try expectBox(right, .{ 1, 0, 0 }, .{ 3, 2, 0 });
}

test "a model's sidecar shapes its collider exactly as it shapes the picture" {
    var project = try Project.init();
    defer project.deinit();
    try project.write("assets/cube.glb.import.json", "{\"scale\": 2}\n");
    try project.write("assets/two_nodes.gltf.import.json", "{\"up_axis\": \"z\", \"merge\": true}\n");
    var cache = mesh_shapes.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(project.root);

    const cube = cache.get("assets/cube.glb") orelse return error.NoGeometry;
    try expectBox(cube, .{ -1, -1, -1 }, .{ 1, 1, 1 });

    // Z-up: the file's (x, y, z) lands at (x, z, -y), so the triangles that
    // stood in the XY plane now lie in XZ. Merged, it is one shape whole.
    const turned = cache.get("assets/two_nodes.gltf") orelse return error.NoGeometry;
    try expectBox(turned, .{ -1, 0, -2 }, .{ 3, 0, 0 });
    try expectEqual(@as(usize, 6), turned.indices.len);
}

test "invalidating a file or its sidecar drops every collider built from it" {
    var project = try Project.init();
    defer project.deinit();
    var cache = mesh_shapes.Cache.init(allocator);
    defer cache.deinit();
    cache.setRoot(project.root);

    _ = cache.get("assets/two_nodes.gltf#Left") orelse return error.NoGeometry;
    _ = cache.get("assets/two_nodes.gltf#Right") orelse return error.NoGeometry;
    _ = cache.get("assets/cube.glb") orelse return error.NoGeometry;
    try expectEqual(@as(usize, 3), cache.entries.count());

    // A sidecar edit drops the file it describes — every `#Node` of it — and
    // nothing else.
    try project.write("assets/two_nodes.gltf.import.json", "{\"scale\": 3}\n");
    cache.invalidate("assets/two_nodes.gltf.import.json");
    try expectEqual(@as(usize, 1), cache.entries.count());
    const tripled = cache.get("assets/two_nodes.gltf#Right") orelse return error.NoGeometry;
    try expectBox(tripled, .{ 3, 0, 0 }, .{ 9, 6, 0 });

    // A file that failed is forgotten too, so fixing it on disk is enough.
    try expect(cache.get("assets/late.glb") == null);
    const late = try fixtures.cubeGlb(allocator);
    defer allocator.free(late);
    try project.write("assets/late.glb", late);
    try expect(cache.get("assets/late.glb") == null);
    cache.invalidate("assets\\late.glb");
    try expect(cache.get("assets/late.glb") != null);
}

/// A ball dropped onto a wide static floor made from `assets/cube.glb` as a
/// `mesh` collider, stepped for three seconds. Answers where it came to rest.
fn restingHeight(simulation: *PhysicsWorld) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .scale = math.vec3(20, 1, 20) });
    try world.setComponent(floor, components.RigidBody, .{ .motion = .static });
    var collider = components.Collider{ .shape = .mesh, .scaled = true };
    const mesh = "assets/cube.glb";
    @memcpy(collider.mesh[0..mesh.len], mesh);
    collider.mesh_len = mesh.len;
    try world.setComponent(floor, components.Collider, collider);

    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(ball, components.RigidBody, .{ .motion = .dynamic, .restitution = 0 });
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.5 });

    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const rest = world.getComponent(ball, Transform).?.position[1];
    // Stop: the next scene rebuilds every body, the way `Session` does it.
    simulation.reset();
    return rest;
}

test "a sidecar edit reaches the simulation through PhysicsWorld.invalidateAsset" {
    var project = try Project.init();
    defer project.deinit();
    const simulation = try PhysicsWorld.createForProject(allocator, project.root);
    defer simulation.destroy();

    // The cube's top face is at y = 0.5, so a 0.5 m ball rests at about 1.
    const plain = try restingHeight(simulation);
    try expect(plain > 0.9 and plain < 1.1);

    // Doubled by its sidecar, the top face is at 1 and the ball rests at 1.5 —
    // once the world has been told the file changed, and not before.
    try project.write("assets/cube.glb.import.json", "{\"scale\": 2}\n");
    const stale = try restingHeight(simulation);
    try expect(stale > 0.9 and stale < 1.1);
    simulation.invalidateAsset("assets/cube.glb.import.json");
    const doubled = try restingHeight(simulation);
    try expect(doubled > 1.4 and doubled < 1.6);
}

/// A character dropped beside the middle of a static island drawn by
/// `assets/cube.glb` (made 10 m wide by its sidecar), whose collider is
/// `shape` and names no file. Answers the character's height after two seconds.
fn landingHeight(simulation: *PhysicsWorld, shape: components.ColliderShape) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const island = try world.createNamedEntity("Island");
    try world.setComponent(island, Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/cube.glb");
    try world.setComponent(island, components.MeshRenderer, renderer);
    try world.setComponent(island, components.RigidBody, .{ .motion = .static });
    try world.setComponent(island, components.Collider, .{ .shape = shape });

    // 3 m from the middle: on the 10 m island, far off the 1 m box a collider
    // with no shape would be.
    const fox = try world.createNamedEntity("Fox");
    try world.setComponent(fox, Transform, .{ .position = math.vec3(3, 8, 0) });
    try world.setComponent(fox, components.CharacterBody, .{});

    var frame: u32 = 0;
    while (frame < 120) : (frame += 1) {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const height = world.getComponent(fox, Transform).?.position[1];
    simulation.reset();
    return height;
}

test "a convex or mesh collider that names no file takes its entity's own MeshRenderer model" {
    var project = try Project.init();
    defer project.deinit();
    try project.write("assets/cube.glb.import.json", "{\"scale\": 10}\n");
    const simulation = try PhysicsWorld.createForProject(allocator, project.root);
    defer simulation.destroy();

    // The island's top is at y = 5; the character stands on it, not below it.
    for ([_]components.ColliderShape{ .convex, .mesh }) |shape| {
        const height = try landingHeight(simulation, shape);
        try expect(height > 5 and height < 7);
    }
}

test "convex and mesh ShapeSettings are built once per model across instances and resets, and invalidated when the asset changes" {
    var project = try Project.init();
    defer project.deinit();
    const simulation = try PhysicsWorld.createForProject(allocator, project.root);
    defer simulation.destroy();

    for (0..2) |_| {
        var world = World.init(allocator);
        defer world.deinit();
        for (0..8) |island_index| {
            const island = try world.createEntity();
            const scale_factor: f32 = if (island_index % 2 == 0) 1.0 else 2.0;
            try world.setComponent(island, Transform, .{
                .position = math.vec3(@as(f32, @floatFromInt(island_index)) * 4.0, 0, 0),
                .scale = math.vec3(scale_factor, scale_factor, scale_factor),
            });
            var collider = components.Collider{ .shape = .convex, .scaled = true };
            const mesh = "assets/cube.glb";
            @memcpy(collider.mesh[0..mesh.len], mesh);
            collider.mesh_len = mesh.len;
            try world.setComponent(island, components.RigidBody, .{ .motion = .static });
            try world.setComponent(island, components.Collider, collider);
        }
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.reset();
    }
    try std.testing.expectEqual(@as(u64, 1), simulation.shapeBuildCount());

    // `.mesh` is its own cached entry, reused across resets until invalidated.
    _ = try restingHeight(simulation);
    _ = try restingHeight(simulation);
    try std.testing.expectEqual(@as(u64, 2), simulation.shapeBuildCount());

    try project.write("assets/cube.glb.import.json", "{\"scale\": 2}\n");
    simulation.invalidateAsset("assets/cube.glb.import.json");
    const after = try restingHeight(simulation);
    try expect(after > 1.4 and after < 1.6);
    try std.testing.expectEqual(@as(u64, 3), simulation.shapeBuildCount());
}

/// `shape` made from `assets/cube.glb`.
fn cubeCollider(shape: components.ColliderShape) components.Collider {
    var out = components.Collider{ .shape = shape };
    const mesh = "assets/cube.glb";
    @memcpy(out.mesh[0..mesh.len], mesh);
    out.mesh_len = mesh.len;
    return out;
}

/// Where a dynamic cube (half a metre each way, `shape` from `assets/cube.glb`)
/// dropped from 4 m is after five seconds, over a floor whose top is at y = 0.
fn droppedOnto(simulation: *PhysicsWorld, shape: components.ColliderShape, floor_shape: components.ColliderShape, motion: components.MotionType) !f32 {
    var world = World.init(allocator);
    defer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, components.RigidBody, .{ .motion = motion });
    var ground = cubeCollider(floor_shape);
    ground.scaled = true;
    // The cube is a metre across: 20 m wide, its top at 0.
    try world.setComponent(floor, Transform, switch (floor_shape) {
        .plane => .{},
        else => .{ .position = math.vec3(0, -0.5, 0), .scale = math.vec3(20, 1, 20) },
    });
    try world.setComponent(floor, components.Collider, ground);

    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(0, 4, 0) });
    try world.setComponent(crate, components.RigidBody, .{ .motion = .dynamic });
    try world.setComponent(crate, components.Collider, cubeCollider(shape));

    for (0..300) |_| {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const height = world.getComponent(crate, Transform).?.position[1];
    simulation.reset();
    return height;
}

test "a moving body with a mesh collider rests on a box, a plane and a convex, and falls through another mesh; a convex one rests on all four" {
    var project = try Project.init();
    defer project.deinit();
    const simulation = try PhysicsWorld.createForProject(allocator, project.root);
    defer simulation.destroy();
    for ([_]components.MotionType{ .static, .kinematic }) |motion| {
        for ([_]components.ColliderShape{ .box, .plane, .convex, .mesh }) |floor| {
            try expectApproxEqAbs(@as(f32, 0.5), try droppedOnto(simulation, .convex, floor, motion), 0.05);
            const height = try droppedOnto(simulation, .mesh, floor, motion);
            // Jolt has no mesh against mesh.
            if (floor == .mesh) try expect(height < -50) else try expectApproxEqAbs(@as(f32, 0.5), height, 0.05);
        }
    }
}
