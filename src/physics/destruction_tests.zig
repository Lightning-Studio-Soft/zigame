//! A breakable's pieces and the import settings of the file they come from
//! (docs/PHYSICS.md → "Destruction", docs/ASSETS.md → "Import settings"): the
//! pieces are measured as they are drawn, so `scale`, `up_axis` and `merge`
//! in the file's sidecar reach their colliders, their places and the way they
//! fly, in both engines, and a changed sidecar or file reaches the next break.
const std = @import("std");
const destruction = @import("destruction.zig");
const physics_world = @import("world.zig");
const layers = @import("layers.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const math = @import("../math/vec.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics_world.PhysicsWorld;
const allocator = std.testing.allocator;
const engines = [_]physics_world.Engine{ .three_d, .two_d };

/// A project folder holding only `assets/`.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(blocking_io.io(), "assets");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .root = try allocator.dupe(u8, buffer[0..length]) };
    }

    fn deinit(self: *Project) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Project, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
    }

    /// The fractured box of `half` extents, always cut the same way.
    fn writeBox(self: *Project, path: []const u8, half: [3]f32) !void {
        const bytes = try fixtures.fracturedBoxGlb(allocator, half, 6, 7);
        defer allocator.free(bytes);
        try self.write(path, bytes);
    }
};

/// A floor and one breakable wall whose middle is 1 m up, broken by a blow
/// that came from +X.
const Broken = struct {
    world: World,
    simulation: *PhysicsWorld,
    state: destruction.State,
    made: u32,

    fn init(self: *Broken, engine: physics_world.Engine, project: *const Project, file: []const u8) !void {
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        self.simulation = try PhysicsWorld.createWith(allocator, engine);
        errdefer self.simulation.destroy();
        self.simulation.configure(project.root, layers.Matrix.init());
        self.state = destruction.State.init(allocator);
        errdefer self.state.deinit();
        const ground = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(ground, Transform, .{});
        try self.world.setComponent(ground, components.RigidBody, .{ .motion = .static, .friction = 0.8 });
        try self.world.setComponent(ground, components.Collider, .{ .shape = .plane });
        const wall = try self.world.createNamedEntity("Wall");
        try self.world.setComponent(wall, Transform, .{ .position = math.vec3(0, 1, 0) });
        try self.world.setComponent(wall, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(wall, components.Collider, .{ .shape = .box, .size = math.vec3(0.15, 1, 1) });
        var breakable = components.Breakable{ .despawn_after = 0 };
        breakable.setPieces(file);
        try self.world.setComponent(wall, components.Breakable, breakable);
        self.simulation.sync(&self.world);
        self.made = try destruction.shatter(&self.state, self.simulation, &self.world, project.root, wall, 40, math.vec3(-1, 0, 0));
    }

    fn deinit(self: *Broken) void {
        self.state.deinit();
        self.simulation.destroy();
        self.world.deinit();
    }

    /// The pieces, in the order they were made.
    fn pieces(self: *Broken) []const Entity {
        return self.world.entitiesWith(components.MeshRenderer);
    }

    fn run(self: *Broken, frames: usize) void {
        for (0..frames) |_| {
            self.simulation.sync(&self.world);
            self.simulation.step(1.0 / 60.0);
            self.simulation.writeBack(&self.world);
        }
    }

    fn position(self: *Broken, entity: Entity) math.Vec {
        return self.world.getComponent(entity, Transform).?.position;
    }
};

fn expectNear(expected: math.Vec, actual: math.Vec, tolerance: f32) !void {
    inline for (0..3) |axis| try std.testing.expectApproxEqAbs(expected[axis], actual[axis], tolerance);
}

test "a pieces file made in centimetres and imported at scale 0.01 breaks like the same wall made in metres" {
    var project = try Project.init();
    defer project.deinit();
    try project.writeBox("assets/metres.glb", .{ 0.15, 1, 1 });
    try project.writeBox("assets/centimetres.glb", .{ 15, 100, 100 });
    try project.write("assets/centimetres.glb.import.json", "{\"scale\": 0.01}\n");
    for (engines) |engine| {
        var real: Broken = undefined;
        try real.init(engine, &project, "assets/metres.glb");
        defer real.deinit();
        var scaled: Broken = undefined;
        try scaled.init(engine, &project, "assets/centimetres.glb");
        defer scaled.deinit();
        try std.testing.expectEqual(@as(u32, 6), real.made);
        try std.testing.expectEqual(@as(u32, 6), scaled.made);
        real.run(60);
        scaled.run(60);
        for (real.pieces(), scaled.pieces()) |a, b| {
            const one = real.world.getComponent(a, components.Collider).?;
            const two = scaled.world.getComponent(b, components.Collider).?;
            try expectNear(one.size, two.size, 1.0e-4);
            try expectNear(one.offset, two.offset, 1.0e-4);
            // A second later both lie on the floor. (Not in the same place:
            // rubble tumbles differently for the last digit of a vertex.) A
            // piece's position is the wall's middle, up to a metre from it.
            for ([_]math.Vec{ real.position(a), scaled.position(b) }) |at| {
                try std.testing.expect(at[1] > -1 and at[1] < 2);
                try std.testing.expect(@abs(at[0]) < 5);
            }
        }
    }
}

test "a pieces file whose up axis is z stands up, and its pieces fly apart the way they stand" {
    var project = try Project.init();
    defer project.deinit();
    // 2 m tall and 1 m deep, modelled with z up.
    try project.writeBox("assets/blender.glb", .{ 0.15, 0.5, 1 });
    try project.write("assets/blender.glb.import.json", "{\"up_axis\": \"z\"}\n");
    for (engines) |engine| {
        var broken: Broken = undefined;
        try broken.init(engine, &project, "assets/blender.glb");
        defer broken.deinit();
        try std.testing.expectEqual(@as(u32, 6), broken.made);
        const layout = broken.state.layouts.get("assets/blender.glb").?;
        var top: f32 = 0;
        var depth: f32 = 0;
        for (layout.pieces, broken.pieces()) |piece, entity| {
            top = @max(top, piece.centre[1] + piece.half[1]);
            depth = @max(depth, piece.centre[2] + piece.half[2]);
            // Up if it was above the middle, down if below.
            const velocity = broken.simulation.getVelocity(entity).?;
            try std.testing.expect(velocity[1] * piece.centre[1] > 0);
        }
        try std.testing.expectApproxEqAbs(@as(f32, 1), top, 1.0e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), depth, 1.0e-3);
    }
}

test "a pieces file its import settings merge into one mesh breaks into that one mesh, drawn and solid" {
    var project = try Project.init();
    defer project.deinit();
    try project.writeBox("assets/merged.glb", .{ 0.15, 1, 1 });
    try project.write("assets/merged.glb.import.json", "{\"merge\": true}\n");
    for (engines) |engine| {
        var broken: Broken = undefined;
        try broken.init(engine, &project, "assets/merged.glb");
        defer broken.deinit();
        // `#Piece0` names nothing in a merged file: it would draw nothing.
        try std.testing.expectEqual(@as(u32, 1), broken.made);
        const piece = broken.pieces()[0];
        try std.testing.expectEqualStrings("assets/merged.glb#merged", broken.world.getComponent(piece, components.MeshRenderer).?.getMesh());
        try expectNear(math.vec3(0.15, 1, 1), broken.world.getComponent(piece, components.Collider).?.size, 1.0e-3);
    }
}
