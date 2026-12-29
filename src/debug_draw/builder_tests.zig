//! **Each debug-draw layer puts its lines where the thing is** (`builder.zig`),
//! measured on vertices with no device. The GPU half — that those vertices
//! reach the picture, in both hosts and through the screenshot door — is
//! `gpu/debug_draw_render_tests.zig`.
//!
//! The camera here is orthographic, so a vertex's position across the view is
//! exactly where the shape is (the pull towards the camera only moves depth);
//! a test that needs depth looks from above instead.
const std = @import("std");
const math = @import("../math/vec.zig");
const builder_mod = @import("builder.zig");
const body_draw = @import("body_draw.zig");
const pen_mod = @import("pen.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const layers = @import("../physics/layers.zig");
const ropes_mod = @import("../physics/ropes.zig");
const fixtures = @import("../assets/fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Stage = @import("../physics/ragdoll_fixture.zig").Stage;
const Builder = builder_mod.Builder;
const Toggles = builder_mod.Toggles;
const View = pen_mod.View;
const Batch = overlay_batch.Batch;
const Vec = math.Vec;
const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

// ─── Fixtures ───────────────────────────────────────────────────────────────

/// Looking down -Z from z = 50 with 10 m above and below the centre, on an
/// 800 x 600 target: x and y of a vertex are the world's x and y.
fn frontView() View {
    const view = math.lookToRh(math.vec3(0, 0, 50), math.vec3(0, 0, -1), math.vec3(0, 1, 0));
    const proj = math.orthographicOffCenterRh(-10 * 800.0 / 600.0, 10 * 800.0 / 600.0, 10, -10, 0.1, 200);
    return View.init(view, proj, 800, 600);
}

/// Looking straight down -Y from y = 50: x and z are exact.
fn topView() View {
    const view = math.lookToRh(math.vec3(0, 50, 0), math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    const proj = math.orthographicOffCenterRh(-30 * 800.0 / 600.0, 30 * 800.0 / 600.0, 30, -30, 0.1, 200);
    return View.init(view, proj, 800, 600);
}

/// A world, a batch and a builder, torn down together.
const Scene = struct {
    world: World,
    batch: Batch,
    builder: Builder,
    physics: ?*PhysicsWorld = null,

    fn init() Scene {
        return .{ .world = World.init(allocator), .batch = Batch.init(allocator), .builder = Builder.init(allocator) };
    }

    fn deinit(self: *Scene) void {
        if (self.physics) |simulation| simulation.destroy();
        self.builder.deinit();
        self.batch.deinit();
        self.world.deinit();
    }

    fn withPhysics(self: *Scene, engine: physics.Engine, matrix: layers.Matrix, root: []const u8) !void {
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        simulation.configure(root, matrix);
        self.physics = simulation;
    }

    fn draw(self: *Scene, toggles: Toggles, view: View) !builder_mod.Stats {
        self.batch.reset();
        return self.builder.build(&self.batch, .{ .world = &self.world, .physics = self.physics, .toggles = toggles, .view = view });
    }

    fn spawn(self: *Scene, name: []const u8, position: Vec) !u32 {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, Transform, .{ .position = position });
        return entity;
    }

    fn step(self: *Scene, frames: u32) void {
        const simulation = self.physics.?;
        for (0..frames) |_| {
            simulation.sync(&self.world);
            simulation.step(physics.fixed_dt);
            simulation.writeBack(&self.world);
        }
    }
};

fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}

fn onLayer(collider: Collider, layer: []const u8) Collider {
    var copy = collider;
    setText(&copy.layer, &copy.layer_len, layer);
    return copy;
}

/// The smallest box holding every vertex the batch has.
const Bounds = struct {
    min: [3]f32 = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
    max: [3]f32 = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },

    fn of(batch: *const Batch) Bounds {
        var bounds: Bounds = .{};
        for ([_][]const overlay_batch.Vertex{ batch.lines.items, batch.triangles.items }) |list| {
            for (list) |vertex| {
                for (0..3) |axis| {
                    bounds.min[axis] = @min(bounds.min[axis], vertex.position[axis]);
                    bounds.max[axis] = @max(bounds.max[axis], vertex.position[axis]);
                }
            }
        }
        return bounds;
    }
};

fn hasColor(batch: *const Batch, color: [4]f32) bool {
    for ([_][]const overlay_batch.Vertex{ batch.lines.items, batch.triangles.items }) |list| {
        for (list) |vertex| {
            if (std.meta.eql(vertex.color, color)) return true;
        }
    }
    return false;
}

fn onlyColor(batch: *const Batch, color: [4]f32) bool {
    if (batch.isEmpty()) return false;
    for ([_][]const overlay_batch.Vertex{ batch.lines.items, batch.triangles.items }) |list| {
        for (list) |vertex| {
            if (!std.meta.eql(vertex.color, color)) return false;
        }
    }
    return true;
}

fn dimmed(color: [4]f32) [4]f32 {
    const factor = builder_mod.static_brightness;
    return .{ color[0] * factor, color[1] * factor, color[2] * factor, color[3] };
}

/// A floor and a crate: the scene most of the tests start from.
fn floorAndCrate(scene: *Scene) !void {
    const floor = try scene.spawn("Floor", math.vec3(0, 0, 0));
    try scene.world.setComponent(floor, RigidBody, .{ .motion = .static });
    try scene.world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(5, 0.5, 5) });
    const light = try scene.spawn("Lamp", math.vec3(0, 3, 0));
    try scene.world.setComponent(light, components.LightComponent, .{ .kind = .point, .range = 4 });
}

// ─── Off means nothing ──────────────────────────────────────────────────────

test "nothing is drawn while every layer is off" {
    var scene = Scene.init();
    defer scene.deinit();
    try floorAndCrate(&scene);
    const stats = try scene.draw(.{}, frontView());
    try expect(scene.batch.isEmpty());
    try expectEqual(@as(u32, 0), stats.shapes);
    // …and a layer that has nothing to draw draws nothing either.
    const audio = try scene.draw(.{ .audio = true, .waypoints = true, .probes = true }, frontView());
    try expect(scene.batch.isEmpty());
    try expectEqual(@as(u32, 0), audio.shapes);
}

// ─── Colliders ──────────────────────────────────────────────────────────────

test "a box collider offset from its mesh is drawn at the collider, not at the mesh" {
    var scene = Scene.init();
    defer scene.deinit();
    const crate = try scene.spawn("Crate", math.vec3(0, 1, 0));
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try scene.world.setComponent(crate, components.MeshRenderer, mesh);
    try scene.world.setComponent(crate, RigidBody, .{ .motion = .static });
    try scene.world.setComponent(crate, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .offset = math.vec3(3, 0, 0) });

    const stats = try scene.draw(.{ .colliders = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    // Twelve edges.
    try expectEqual(@as(usize, 24), scene.batch.lines.items.len);
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 2.5), bounds.min[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 3.5), bounds.max[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 0.5), bounds.min[1], 1e-4);
    try expectApproxEqAbs(@as(f32, 1.5), bounds.max[1], 1e-4);
    // Nothing where the mesh is.
    try expect(bounds.min[0] > 2);
}

test "the offset turns with the entity, as the body's centre does" {
    var scene = Scene.init();
    defer scene.deinit();
    const crate = try scene.spawn("Crate", math.vec3(1, 0, 0));
    try scene.world.setComponent(crate, Transform, Transform.ident.translate(math.vec3(1, 0, 0)).withRotation(math.vec3_up, math.toRadians(90)));
    try scene.world.setComponent(crate, RigidBody, .{ .motion = .static });
    try scene.world.setComponent(crate, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .offset = math.vec3(3, 0, 0) });
    _ = try scene.draw(.{ .colliders = true }, topView());
    const bounds = Bounds.of(&scene.batch);
    // +X turned 90° about Y is -Z: the box sits at (1, 0, -3).
    try expectApproxEqAbs(@as(f32, 0.5), bounds.min[0], 1e-3);
    try expectApproxEqAbs(@as(f32, 1.5), bounds.max[0], 1e-3);
    try expectApproxEqAbs(@as(f32, -3.5), bounds.min[2], 1e-3);
    try expectApproxEqAbs(@as(f32, -2.5), bounds.max[2], 1e-3);
}

test "a collider's colour is its layer; static is dimmer; no body is grey and dashed" {
    const matrix = layers.fromManifest(allocator, "{\"collision\":{\"layers\":[\"default\",\"ground\",\"enemy\"]}}");
    const Case = struct { rigid: ?RigidBody, collider: Collider, color: [4]f32, dashed: bool };
    const cases = [_]Case{
        .{ .rigid = .{ .motion = .static }, .collider = onLayer(.{}, "ground"), .color = dimmed(builder_mod.layerColor(1)), .dashed = false },
        .{ .rigid = .{ .motion = .dynamic }, .collider = onLayer(.{}, "enemy"), .color = builder_mod.layerColor(2), .dashed = false },
        .{ .rigid = .{ .motion = .kinematic }, .collider = .{}, .color = builder_mod.layerColor(0), .dashed = false },
        // A `Collider` and no `RigidBody` is no body at all: the floor you can
        // see and physics cannot.
        .{ .rigid = null, .collider = onLayer(.{}, "ground"), .color = builder_mod.inert_color, .dashed = true },
        // Switched off: out of the simulation.
        .{ .rigid = .{ .motion = .static }, .collider = .{ .enabled = false }, .color = builder_mod.inert_color, .dashed = true },
    };
    for (cases) |case| {
        var scene = Scene.init();
        defer scene.deinit();
        try scene.withPhysics(.three_d, matrix, "");
        const entity = try scene.spawn("Thing", math.vec3(0, 0, 0));
        if (case.rigid) |rigid| try scene.world.setComponent(entity, RigidBody, rigid);
        try scene.world.setComponent(entity, Collider, case.collider);
        _ = try scene.draw(.{ .colliders = true }, frontView());
        try expect(onlyColor(&scene.batch, case.color));
        // Solid is exactly the twelve edges; dashed is many more pieces.
        if (case.dashed) try expect(scene.batch.lines.items.len > 24) else try expectEqual(@as(usize, 24), scene.batch.lines.items.len);
    }
}

test "a collider on a character entity has no body: the CharacterBody's capsule is what physics sees" {
    var scene = Scene.init();
    defer scene.deinit();
    const hero = try scene.spawn("Hero", math.vec3(0, 0.9, 0));
    try scene.world.setComponent(hero, components.CharacterBody, .{});
    try scene.world.setComponent(hero, RigidBody, .{ .motion = .dynamic });
    try scene.world.setComponent(hero, Collider, .{ .shape = .box, .size = math.vec3(3, 3, 3) });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    // The box is grey (ignored); the capsule is in the default layer's hue,
    // 1.8 m tall around y = 0.9.
    try expect(hasColor(&scene.batch, builder_mod.inert_color));
    try expect(hasColor(&scene.batch, builder_mod.layerColor(0)));
    var capsule_top: f32 = -std.math.inf(f32);
    var capsule_bottom: f32 = std.math.inf(f32);
    for (scene.batch.lines.items) |vertex| {
        if (!std.meta.eql(vertex.color, builder_mod.layerColor(0))) continue;
        capsule_top = @max(capsule_top, vertex.position[1]);
        capsule_bottom = @min(capsule_bottom, vertex.position[1]);
    }
    try expectApproxEqAbs(@as(f32, 1.8), capsule_top, 1e-3);
    try expectApproxEqAbs(@as(f32, 0.0), capsule_bottom, 1e-3);
}

test "a crouched character's capsule is drawn as physics has it, from the same feet" {
    var scene = Scene.init();
    defer scene.deinit();
    const hero = try scene.spawn("Hero", math.vec3(0, 0.9, 0));
    try scene.world.setComponent(hero, components.CharacterBody, .{ .crouch = true, .crouch_drop = 0.8 });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    var top: f32 = -std.math.inf(f32);
    var bottom: f32 = std.math.inf(f32);
    for (scene.batch.lines.items) |vertex| {
        top = @max(top, vertex.position[1]);
        bottom = @min(bottom, vertex.position[1]);
    }
    try expectApproxEqAbs(@as(f32, 1.0), top, 1e-3);
    try expectApproxEqAbs(@as(f32, 0.0), bottom, 1e-3);
}

test "a sphere, a capsule and a plane are drawn at the size their body has" {
    {
        var scene = Scene.init();
        defer scene.deinit();
        const ball = try scene.spawn("Ball", math.vec3(1, 2, 0));
        try scene.world.setComponent(ball, RigidBody, .{});
        try scene.world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 2 });
        _ = try scene.draw(.{ .colliders = true }, frontView());
        // Every vertex on the sphere (the circles and the outline).
        for (scene.batch.lines.items) |vertex| {
            const offset = math.vec3(vertex.position[0] - 1, vertex.position[1] - 2, vertex.position[2] - pen_mod.ortho_pull);
            try expectApproxEqAbs(@as(f32, 2), math.length3(offset)[0], 1e-3);
        }
    }
    {
        var scene = Scene.init();
        defer scene.deinit();
        const pill = try scene.spawn("Pill", math.vec3(0, 0, 0));
        try scene.world.setComponent(pill, RigidBody, .{});
        try scene.world.setComponent(pill, Collider, .{ .shape = .capsule, .radius = 0.5, .height = 3 });
        _ = try scene.draw(.{ .colliders = true }, frontView());
        const bounds = Bounds.of(&scene.batch);
        // Tip to tip.
        try expectApproxEqAbs(@as(f32, -1.5), bounds.min[1], 1e-3);
        try expectApproxEqAbs(@as(f32, 1.5), bounds.max[1], 1e-3);
        try expectApproxEqAbs(@as(f32, 0.5), bounds.max[0], 1e-3);
    }
    {
        var scene = Scene.init();
        defer scene.deinit();
        const ground = try scene.spawn("Ground", math.vec3(0, 2, 0));
        try scene.world.setComponent(ground, RigidBody, .{ .motion = .static });
        try scene.world.setComponent(ground, Collider, .{ .shape = .plane });
        _ = try scene.draw(.{ .colliders = true }, frontView());
        // The top face is at the entity's Y, drawn as a grid round it.
        const bounds = Bounds.of(&scene.batch);
        try expectApproxEqAbs(@as(f32, 2), bounds.min[1], 1e-4);
        try expectApproxEqAbs(@as(f32, 2), bounds.max[1], 1e-4);
        try expectApproxEqAbs(-builder_mod.plane_grid_half, bounds.min[0], 1e-3);
    }
}

test "scaled follows Transform.scale and an unscaled collider does not" {
    for ([_]bool{ false, true }) |scaled| {
        var scene = Scene.init();
        defer scene.deinit();
        const crate = try scene.spawn("Crate", math.vec3(0, 0, 0));
        try scene.world.setComponent(crate, Transform, Transform.ident.withScaleVec(math.vec3(4, 2, 1)));
        try scene.world.setComponent(crate, RigidBody, .{ .motion = .static });
        try scene.world.setComponent(crate, Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .scaled = scaled });
        _ = try scene.draw(.{ .colliders = true }, frontView());
        const bounds = Bounds.of(&scene.batch);
        try expectApproxEqAbs(@as(f32, if (scaled) 2 else 0.5), bounds.max[0], 1e-4);
        try expectApproxEqAbs(@as(f32, if (scaled) 1 else 0.5), bounds.max[1], 1e-4);
    }
}

test "a mesh collider is its file's triangles, and a file that cannot be had is its size as a box" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    try tmp.dir.createDirPath(io, "assets");
    const glb = try fixtures.boxGlb(allocator, .{ 1, 0.25, 2 });
    defer allocator.free(glb);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/slab.glb", .data = glb });

    for ([_][]const u8{ "assets/slab.glb", "assets/missing.glb" }) |path| {
        var scene = Scene.init();
        defer scene.deinit();
        try scene.withPhysics(.three_d, layers.Matrix.init(), buffer[0..length]);
        const floor = try scene.spawn("Floor", math.vec3(0, 0, 0));
        try scene.world.setComponent(floor, RigidBody, .{ .motion = .static });
        var collider = Collider{ .shape = .mesh, .size = math.vec3(0.3, 0.3, 0.3) };
        setText(&collider.mesh, &collider.mesh_len, path);
        try scene.world.setComponent(floor, Collider, collider);
        _ = try scene.draw(.{ .colliders = true }, frontView());
        const bounds = Bounds.of(&scene.batch);
        if (std.mem.eql(u8, path, "assets/slab.glb")) {
            // The slab is 2 x 0.5 x 4, drawn triangle by triangle.
            try expectApproxEqAbs(@as(f32, 1), bounds.max[0], 1e-3);
            try expectApproxEqAbs(@as(f32, 0.25), bounds.max[1], 1e-3);
            try expect(scene.batch.lines.items.len > 24);
            try expect(scene.batch.lines.items.len % 6 == 0);
        } else {
            // The body is `size` as a box, and so is the drawing.
            try expectEqual(@as(usize, 24), scene.batch.lines.items.len);
            try expectApproxEqAbs(@as(f32, 0.3), bounds.max[0], 1e-4);
        }
    }
}

test "a mesh collider that names no file is drawn as the model its entity draws, as physics builds it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    try tmp.dir.createDirPath(io, "assets");
    const glb = try fixtures.boxGlb(allocator, .{ 1, 0.25, 2 });
    defer allocator.free(glb);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/slab.glb", .data = glb });

    var scene = Scene.init();
    defer scene.deinit();
    try scene.withPhysics(.three_d, layers.Matrix.init(), buffer[0..length]);
    const floor = try scene.spawn("Floor", math.vec3(0, 0, 0));
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/slab.glb");
    try scene.world.setComponent(floor, components.MeshRenderer, renderer);
    try scene.world.setComponent(floor, RigidBody, .{ .motion = .static });
    try scene.world.setComponent(floor, Collider, .{ .shape = .convex, .size = math.vec3(0.3, 0.3, 0.3) });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    // The slab's triangles, not a 0.3 m box.
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 1), bounds.max[0], 1e-3);
    try expect(scene.batch.lines.items.len > 24);
}

test "a tile map's solid cells are drawn as the merged boxes its body is made of" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    try tmp.dir.createDirPath(io, "assets");
    // A floor of four cells under one pillar: two boxes, not five.
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/level.map", .data = "-1,-1,-1,1\n1,1,1,1\n" });

    var scene = Scene.init();
    defer scene.deinit();
    try scene.withPhysics(.three_d, layers.Matrix.init(), buffer[0..length]);
    const map = try scene.spawn("Level", math.vec3(0, 2, 0));
    var tilemap = components.Tilemap{ .solid = .filled };
    tilemap.setMap("assets/level.map");
    try scene.world.setComponent(map, components.Tilemap, tilemap);
    const stats = try scene.draw(.{ .colliders = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    try expectEqual(@as(usize, 2 * 24), scene.batch.lines.items.len);
    // Rows run DOWN from the entity: the map spans x 0..4, y 0..2 below y = 2.
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 0), bounds.min[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 4), bounds.max[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 0), bounds.min[1], 1e-4);
    try expectApproxEqAbs(@as(f32, 2), bounds.max[1], 1e-4);
}

test "a 2D project draws what Box2D has: the XY outline at the entity's depth" {
    var scene = Scene.init();
    defer scene.deinit();
    try scene.withPhysics(.two_d, layers.Matrix.init(), "");
    const crate = try scene.spawn("Crate", math.vec3(1, 2, -3));
    try scene.world.setComponent(crate, RigidBody, .{ .motion = .static });
    try scene.world.setComponent(crate, Collider, .{ .shape = .box, .size = math.vec3(1, 0.5, 9) });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    // Four edges of a rectangle, not twelve of a box: z is not simulated.
    try expectEqual(@as(usize, 8), scene.batch.lines.items.len);
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 0), bounds.min[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 2), bounds.max[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 1.5), bounds.min[1], 1e-4);
    try expectApproxEqAbs(@as(f32, 2.5), bounds.max[1], 1e-4);
    try expectApproxEqAbs(@as(f32, -3 + pen_mod.ortho_pull), bounds.min[2], 1e-4);
    try expectApproxEqAbs(@as(f32, -3 + pen_mod.ortho_pull), bounds.max[2], 1e-4);
}

// ─── Triggers ───────────────────────────────────────────────────────────────

test "a trigger body is the triggers layer's, dashed in its layer's hue" {
    var scene = Scene.init();
    defer scene.deinit();
    const zone = try scene.spawn("Zone", math.vec3(0, 0, 0));
    try scene.world.setComponent(zone, RigidBody, .{ .motion = .static, .is_trigger = true });
    try scene.world.setComponent(zone, Collider, .{ .shape = .box, .size = math.vec3(2, 1, 2) });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    try expect(scene.batch.isEmpty());
    _ = try scene.draw(.{ .triggers = true }, frontView());
    try expect(onlyColor(&scene.batch, builder_mod.layerColor(0)));
    try expect(scene.batch.lines.items.len > 24);
}

test "a behaviour's box is the one it tests: around the entity's own position, in amber" {
    var scene = Scene.init();
    defer scene.deinit();
    // A trigger under a parent at x = 100: the behaviour tests its LOCAL
    // position, so that is where it is drawn (`components/volume.zig`).
    const parent = try scene.spawn("Group", math.vec3(100, 0, 0));
    const door = try scene.spawn("Door", math.vec3(5, 0, 0));
    try scene.world.setParent(door, parent);
    try scene.world.setComponent(door, components.Trigger, .{ .size = math.vec3(1, 2, 1), .offset = math.vec3(0, 1, 0) });
    _ = try scene.draw(.{ .triggers = true }, frontView());
    try expect(onlyColor(&scene.batch, builder_mod.volume_color));
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 4), bounds.min[0], 1e-4);
    try expectApproxEqAbs(@as(f32, 6), bounds.max[0], 1e-4);
    try expectApproxEqAbs(@as(f32, -1), bounds.min[1], 1e-4);
    try expectApproxEqAbs(@as(f32, 3), bounds.max[1], 1e-4);

    // A disabled one is grey: there, and not listening.
    try scene.world.setComponent(door, components.Trigger, .{ .enabled = false });
    _ = try scene.draw(.{ .triggers = true }, frontView());
    try expect(onlyColor(&scene.batch, builder_mod.inert_color));
}

test "a collectible's reach is a sphere of its radius" {
    var scene = Scene.init();
    defer scene.deinit();
    const coin = try scene.spawn("Coin", math.vec3(0, 1, 0));
    try scene.world.setComponent(coin, components.Collectible, .{ .radius = 1.5 });
    const stats = try scene.draw(.{ .triggers = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 2.5), bounds.max[1], 1e-3);
    try expectApproxEqAbs(@as(f32, -0.5), bounds.min[1], 1e-3);
}

// ─── Character probes ───────────────────────────────────────────────────────

test "a character's ground probe is green on the ground and red in the air, below its feet" {
    for ([_]bool{ true, false }) |grounded| {
        var scene = Scene.init();
        defer scene.deinit();
        const hero = try scene.spawn("Hero", math.vec3(0, 0.9, 0));
        try scene.world.setComponent(hero, components.CharacterBody, .{ .grounded = grounded, .ground_normal = math.vec3(0, 1, 0) });
        _ = try scene.draw(.{ .probes = true }, frontView());
        const colour = if (grounded) builder_mod.grounded_color else builder_mod.airborne_color;
        try expect(hasColor(&scene.batch, colour));
        try expect(!hasColor(&scene.batch, if (grounded) builder_mod.airborne_color else builder_mod.grounded_color));
        // The normal only means something on the ground.
        try expectEqual(grounded, hasColor(&scene.batch, builder_mod.normal_color));
        // The probe reaches below the feet (y = 0) by the engine's reach.
        var lowest: f32 = std.math.inf(f32);
        for (scene.batch.lines.items) |vertex| {
            if (std.meta.eql(vertex.color, colour)) lowest = @min(lowest, vertex.position[1]);
        }
        try expect(lowest < -builder_mod.probe_reach + 0.02);
        // The step ring is at the step height.
        try expect(hasColor(&scene.batch, builder_mod.step_color));
    }
}

// ─── Frustum, lights, sound ─────────────────────────────────────────────────

test "the frustum is the active camera's view out to its far plane, or 50 m" {
    for ([_]f32{ 10, 1000 }) |far| {
        var scene = Scene.init();
        defer scene.deinit();
        const eye = try scene.spawn("Camera", math.vec3(0, 0, 0));
        try scene.world.setComponent(eye, components.CameraComponent, .{ .fov = 90, .near = 1, .far = far });
        // A second, inactive camera draws nothing.
        const spare = try scene.spawn("Spare", math.vec3(0, 20, 0));
        try scene.world.setComponent(spare, components.CameraComponent, .{ .active = false });
        _ = try scene.draw(.{ .frustum = true }, topView());
        const bounds = Bounds.of(&scene.batch);
        const depth = @min(far, builder_mod.frustum_max_depth);
        try expectApproxEqAbs(-depth, bounds.min[2], 1e-3);
        try expectApproxEqAbs(@as(f32, -1), bounds.max[2], 1e-3);
        // 90° vertical, at the 4:3 target's aspect.
        try expectApproxEqAbs(depth * 4.0 / 3.0, bounds.max[0], 1e-2);
        // One camera, not two: a cut far plane is dashed, an honest one solid.
        if (far > builder_mod.frustum_max_depth) try expect(scene.batch.lines.items.len > 26) else try expectEqual(@as(usize, 26), scene.batch.lines.items.len);
    }
}

test "a point light is its range, a spot its cone, a sun an arrow" {
    var scene = Scene.init();
    defer scene.deinit();
    const lamp = try scene.spawn("Lamp", math.vec3(0, 3, 0));
    try scene.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .range = 4 });
    _ = try scene.draw(.{ .lights = true }, frontView());
    for (scene.batch.lines.items) |vertex| {
        const offset = math.vec3(vertex.position[0], vertex.position[1] - 3, vertex.position[2] - pen_mod.ortho_pull);
        try expectApproxEqAbs(@as(f32, 4), math.length3(offset)[0], 1e-3);
    }

    try scene.world.setComponent(lamp, components.LightComponent, .{ .kind = .spot, .range = 5, .outer_cone = 30, .inner_cone = 20 });
    // A spot looks down its -Z; turn it to look straight down.
    try scene.world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 3, 0)).withRotation(math.vec3_right, math.toRadians(-90)));
    _ = try scene.draw(.{ .lights = true }, frontView());
    const cone = Bounds.of(&scene.batch);
    // Both rims lie on the range sphere: the outer one range·sin(30°) wide,
    // the inner (20°) one deeper, range·cos(20°) below the light.
    try expectApproxEqAbs(@as(f32, 5 * @sin(math.toRadians(30))), cone.max[0], 1e-3);
    try expectApproxEqAbs(@as(f32, 3 - 5 * @cos(math.toRadians(20))), cone.min[1], 1e-3);

    try scene.world.setComponent(lamp, components.LightComponent, .{ .kind = .directional });
    _ = try scene.draw(.{ .lights = true }, frontView());
    try expect(!scene.batch.isEmpty());
    // The arrow points down its direction (straight down here).
    try expect(Bounds.of(&scene.batch).min[1] < 3 - builder_mod.sun_arrow_length + 0.01);
}

test "a spatial sound shows its min and max distance, a flat one nothing" {
    var scene = Scene.init();
    defer scene.deinit();
    const speaker = try scene.spawn("Speaker", math.vec3(0, 0, 0));
    try scene.world.setComponent(speaker, components.AudioSource, .{ .spatial = false });
    _ = try scene.draw(.{ .audio = true }, frontView());
    try expect(scene.batch.isEmpty());
    try scene.world.setComponent(speaker, components.AudioSource, .{ .spatial = true, .min_distance = 2, .max_distance = 6 });
    _ = try scene.draw(.{ .audio = true }, frontView());
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 6), bounds.max[0], 1e-3);
    // The inner sphere is there too.
    var inner = false;
    for (scene.batch.lines.items) |vertex| {
        const radius = math.length3(math.vec3(vertex.position[0], vertex.position[1], vertex.position[2] - pen_mod.ortho_pull))[0];
        if (@abs(radius - 2) < 1e-3) inner = true;
    }
    try expect(inner);
}

// ─── Waypoints ──────────────────────────────────────────────────────────────

test "a mover's path runs through its points and marks the one it walks to" {
    var scene = Scene.init();
    defer scene.deinit();
    const guard = try scene.spawn("Guard", math.vec3(0, 0, 0));
    var mover = components.Mover{ .mode = .waypoints, .loop = .loop, .point_count = 3, .index = 1 };
    mover.points[0].position = math.vec3(0, 0, 0);
    mover.points[1].position = math.vec3(4, 0, 0);
    mover.points[2].position = math.vec3(4, 3, 0);
    try scene.world.setComponent(guard, components.Mover, mover);
    _ = try scene.draw(.{ .waypoints = true }, frontView());
    const bounds = Bounds.of(&scene.batch);
    try expect(bounds.max[0] > 4 - 1e-3);
    try expect(bounds.max[1] > 3 - 1e-3);
    // The point it walks to (index 1) is white, the others magenta.
    var target_near: bool = false;
    for (scene.batch.lines.items) |vertex| {
        if (!std.meta.eql(vertex.color, builder_mod.target_color)) continue;
        if (@abs(vertex.position[0] - 4) < 0.5 and @abs(vertex.position[1]) < 0.5) target_near = true;
    }
    try expect(target_near);
    try expect(hasColor(&scene.batch, builder_mod.waypoint_color));
}

// ─── Contacts ───────────────────────────────────────────────────────────────

test "a ball resting on the floor makes contact points where it touches, with normals out of the floor" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var scene = Scene.init();
        defer scene.deinit();
        try scene.withPhysics(engine, layers.Matrix.init(), "");
        const floor = try scene.spawn("Floor", math.vec3(0, -0.5, 0));
        try scene.world.setComponent(floor, RigidBody, .{ .motion = .static });
        try scene.world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(10, 0.5, 10) });
        const ball = try scene.spawn("Ball", math.vec3(2, 0.6, 0));
        try scene.world.setComponent(ball, RigidBody, .{ .motion = .dynamic, .restitution = 0 });
        try scene.world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });

        // Stopped: no bodies, no contacts, nothing drawn.
        _ = try scene.draw(.{ .contacts = true }, frontView());
        try expect(scene.batch.isEmpty());

        // A third of a second: landed, at rest, not yet asleep.
        scene.step(20);
        var points: [physics.world.max_contact_points]physics.types.ContactPoint = undefined;
        const count = scene.physics.?.contactPoints(&points);
        try expect(count > 0);
        for (points[0..count]) |contact| {
            // Under the ball, on the floor's top face…
            try expectApproxEqAbs(@as(f32, 2), contact.point[0], 0.1);
            try expectApproxEqAbs(@as(f32, 0), contact.point[1], 0.06);
            // …pushing the ball up, out of the static floor.
            try expect(contact.normal[1] > 0.9);
            try expectEqual(floor, contact.a);
            try expectEqual(ball, contact.b);
        }

        const stats = try scene.draw(.{ .contacts = true }, frontView());
        try expectEqual(@as(u32, @intCast(count)), stats.shapes);
        try expect(hasColor(&scene.batch, builder_mod.contact_color));
        try expect(hasColor(&scene.batch, builder_mod.contact_normal_color));
        // The normal line goes up from the point.
        var highest: f32 = -std.math.inf(f32);
        for (scene.batch.lines.items) |vertex| {
            if (std.meta.eql(vertex.color, builder_mod.contact_normal_color)) highest = @max(highest, vertex.position[1]);
        }
        try expect(highest > 0.3);
    }
}

// ─── Cost ───────────────────────────────────────────────────────────────────

/// Counts allocations, so "a warm frame allocates nothing" is a number.
const CountingAllocator = struct {
    inner: std.mem.Allocator,
    allocations: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.inner.rawAlloc(len, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.inner.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.inner.rawFree(memory, alignment, return_address);
    }

    fn interface(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "a warm frame of every layer allocates nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/level.map", .data = "1,1\n1,1\n" });

    var counting: CountingAllocator = .{ .inner = allocator };
    const counted = counting.interface();
    var world = World.init(allocator);
    defer world.deinit();
    var batch = Batch.init(counted);
    defer batch.deinit();
    var builder = Builder.init(counted);
    defer builder.deinit();
    const simulation = try PhysicsWorld.create(allocator);
    defer simulation.destroy();
    simulation.configure(buffer[0..length], layers.Matrix.init());

    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, .{ .position = math.vec3(0, -0.5, 0) });
    try world.setComponent(floor, RigidBody, .{ .motion = .static });
    try world.setComponent(floor, Collider, .{ .shape = .box, .size = math.vec3(10, 0.5, 10) });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, 0.6, 0) });
    try world.setComponent(ball, RigidBody, .{ .restitution = 0 });
    try world.setComponent(ball, Collider, .{ .shape = .sphere, .radius = 0.5 });
    const map = try world.createNamedEntity("Map");
    try world.setComponent(map, Transform, .{});
    var tilemap = components.Tilemap{ .solid = .filled };
    tilemap.setMap("assets/level.map");
    try world.setComponent(map, components.Tilemap, tilemap);
    const lamp = try world.createNamedEntity("Lamp");
    try world.setComponent(lamp, Transform, .{ .position = math.vec3(0, 3, 0) });
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point });
    for (0..20) |_| {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }

    const input: builder_mod.Input = .{ .world = &world, .physics = simulation, .toggles = Toggles.all, .view = frontView().withStroke(2) };
    _ = try builder.build(&batch, input);
    const warm = batch.vertexCount();
    try expect(warm > 0);
    const before = counting.allocations;
    batch.reset();
    _ = try builder.build(&batch, input);
    try expectEqual(warm, batch.vertexCount());
    try expectEqual(before, counting.allocations);
}

// ─── Phase 17: joints, water, rooms, wheels ─────────────────────────────────

test "a joint draws its anchor, its axis and the rope of a distance joint, in the colliders layer" {
    var scene = Scene.init();
    defer scene.deinit();
    const bar = try scene.spawn("Bar", math.vec3(3, 1, 0));
    try scene.world.setComponent(bar, components.Joint, .{ .kind = .hinge, .anchor = math.vec3(-1, 0, 0), .axis = math.vec3(0, 1, 0) });
    const off = try scene.draw(.{ .triggers = true, .audio = true }, frontView());
    try expect(scene.batch.isEmpty());
    try expectEqual(@as(u32, 0), off.shapes);
    const on = try scene.draw(.{ .colliders = true }, frontView());
    try expectEqual(@as(u32, 1), on.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.joint_color));
    // The cross sits on the anchor, 1 m left of the bar's origin; the axis runs up and down.
    const bounds = Bounds.of(&scene.batch);
    try expect(bounds.min[0] < 2.1 and bounds.max[0] > 1.9 and bounds.max[0] < 2.5);
    try expect(bounds.max[1] > 1.5 and bounds.min[1] < 0.5);

    // A rope from a ball to the world point (0, 8, 0): the lines reach it.
    const bob = try scene.spawn("Bob", math.vec3(-4, 2, 0));
    try scene.world.setComponent(bob, components.Joint, .{ .kind = .distance, .target_anchor = math.vec3(0, 8, 0), .max_distance = 7 });
    _ = try scene.draw(.{ .colliders = true }, frontView());
    try expectApproxEqAbs(@as(f32, 8), Bounds.of(&scene.batch).max[1], 0.2);
    // A snapped joint is grey.
    scene.world.getComponentMut(bar, components.Joint).?.broken = true;
    scene.world.getComponentMut(bob, components.Joint).?.enabled = false;
    _ = try scene.draw(.{ .colliders = true }, frontView());
    try expect(onlyColor(&scene.batch, builder_mod.inert_color));
}

test "a pool is its box and its surface, in the triggers layer" {
    var scene = Scene.init();
    defer scene.deinit();
    const pool = try scene.spawn("Pool", math.vec3(0, -1, 0));
    try scene.world.setComponent(pool, components.Buoyancy, .{ .size = math.vec3(4, 2, 3) });
    const stats = try scene.draw(.{ .triggers = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.water_color));
    const bounds = Bounds.of(&scene.batch);
    // Surface at -1 + 2 = 1, bottom at -3, 4 m either side.
    try expectApproxEqAbs(@as(f32, 1), bounds.max[1], 0.05);
    try expectApproxEqAbs(@as(f32, -3), bounds.min[1], 0.05);
    try expectApproxEqAbs(@as(f32, 4), bounds.max[0], 0.05);
}

test "a pool that follows its Water is drawn where that is, from its floor to its crests" {
    var scene = Scene.init();
    defer scene.deinit();
    const pool = try scene.spawn("Pool", math.vec3(0, -1, 0));
    try scene.world.setComponent(pool, components.Buoyancy, .{ .offset = math.vec3(0, 40, 0), .follow_water = true });
    try scene.world.setComponent(pool, components.Water, .{ .size = .{ 8, 6, 0, 0 }, .wave_height = 1, .depth = 2 });
    const stats = try scene.draw(.{ .triggers = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, -0.5), bounds.max[1], 0.05);
    try expectApproxEqAbs(@as(f32, -3), bounds.min[1], 0.05);
    try expectApproxEqAbs(@as(f32, 4), bounds.max[0], 0.05);
}

test "a reverb zone draws its box and, fade metres in, where the room is full, in the audio layer" {
    var scene = Scene.init();
    defer scene.deinit();
    const hall = try scene.spawn("Hall", math.vec3(0, 0, 0));
    try scene.world.setComponent(hall, components.ReverbZone, .{ .size = math.vec3(6, 3, 6), .fade = 1 });
    const stats = try scene.draw(.{ .audio = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.audio_color));
    try expectApproxEqAbs(@as(f32, 6), Bounds.of(&scene.batch).max[0], 0.05);
    // Two boxes: 24 edges' worth of vertices at least (a box alone is 12).
    const with_fade = scene.batch.vertexCount();
    scene.world.getComponentMut(hall, components.ReverbZone).?.fade = 0;
    _ = try scene.draw(.{ .audio = true }, frontView());
    try expect(scene.batch.vertexCount() < with_fade);
}

test "a vehicle draws a ring per wheel where its layout puts it" {
    var scene = Scene.init();
    defer scene.deinit();
    const car = try scene.spawn("Car", math.vec3(0, 1, 0));
    try scene.world.setComponent(car, components.Vehicle, .{});
    const stats = try scene.draw(.{ .colliders = true }, topView());
    try expectEqual(@as(u32, 1), stats.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.joint_color));
    // Seen from above: rings at x = ±0.9 and z = -1.3 / +1.3, each 0.4 m in radius
    // along the car (the rings stand in the forward/up plane).
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, 0.9), bounds.max[0], 0.05);
    try expectApproxEqAbs(@as(f32, -0.9), bounds.min[0], 0.05);
    try expectApproxEqAbs(@as(f32, 1.7), bounds.max[2], 0.05);
    try expectApproxEqAbs(@as(f32, -1.7), bounds.min[2], 0.05);
}

// ─── Fighting boxes ─────────────────────────────────────────────────────────

test "a fighter's boxes are outlined where the fight wrote them, each kind in its colour" {
    var scene = Scene.init();
    defer scene.deinit();
    const fighter_entity = try scene.spawn("Rei", math.vec3(0, 0, 0));
    var fighter: components.Fighter = .{ .plane_z = -2 };
    fighter.shown[0] = .{ .kind = .hurt, .min = .{ -0.25, 0 }, .max = .{ 0.25, 1.7 } };
    fighter.shown[1] = .{ .kind = .push, .min = .{ -0.2, 0 }, .max = .{ 0.2, 1.6 } };
    fighter.shown[2] = .{ .kind = .hit, .min = .{ 0.2, 1.1 }, .max = .{ 0.75, 1.35 } };
    fighter.shown_count = 3;
    try scene.world.setComponent(fighter_entity, components.Fighter, fighter);

    const stats = try scene.draw(.{ .hitboxes = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    try expect(hasColor(&scene.batch, builder_mod.fight_hurt_color));
    try expect(hasColor(&scene.batch, builder_mod.fight_push_color));
    try expect(hasColor(&scene.batch, builder_mod.fight_hit_color));
    try expect(!hasColor(&scene.batch, builder_mod.fight_throw_color));
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, -0.25), bounds.min[0], 0.05);
    try expectApproxEqAbs(@as(f32, 0.75), bounds.max[0], 0.05);
    try expectApproxEqAbs(@as(f32, 1.7), bounds.max[1], 0.05);

    // Off, and a fighter that shows nothing, draw nothing.
    _ = try scene.draw(.{}, frontView());
    try expect(scene.batch.isEmpty());
    scene.world.getComponentMut(fighter_entity, components.Fighter).?.shown_count = 0;
    _ = try scene.draw(.{ .hitboxes = true }, frontView());
    try expect(scene.batch.isEmpty());
}

// ─── The physics kit (docs/PHYSICS.md -> "Active ragdolls", "Ropes and cables") ──

test "an active ragdoll draws a ring per driven joint in the motors layer, grey and dashed when limp, and its balance target once a step made one" {
    var scene = Scene.init();
    defer scene.deinit();
    const doll = try physics.ragdoll.spawnHumanoid(&scene.world, .{ .at = math.vec3(0, 0, 0) });
    // A plain ragdoll has no motors to draw.
    const plain = try scene.draw(.{ .motors = true }, frontView());
    try expect(scene.batch.isEmpty());
    try expectEqual(@as(u32, 0), plain.shapes);

    try scene.world.setComponent(doll.root, components.ActiveRagdoll, .{});
    // The colliders layer alone does not draw motors.
    _ = try scene.draw(.{ .frustum = true }, frontView());
    try expect(scene.batch.isEmpty());
    // Ten joints: ten rings, and no balance line before a step computed one.
    const rings = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 10), rings.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.motor_color));
    const bounds = Bounds.of(&scene.batch);
    // From the knees (about 0.5 m) to the neck (about 1.5 m), never at the origin.
    try expect(bounds.min[1] > 0.3 and bounds.max[1] > 1.3 and bounds.max[1] < 1.8);

    // After a step the balance target is known: a line from the pelvis and a cross.
    const active = scene.world.getComponentMut(doll.root, components.ActiveRagdoll).?;
    active.pelvis_height = 1.0;
    active.target = math.vec3(0.2, 1.0, 0);
    const balancing = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 11), balancing.shapes);

    // Limp: the rings go grey and there is no target.
    scene.world.getComponentMut(doll.root, components.ActiveRagdoll).?.limp = true;
    const limp = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 10), limp.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.inert_color));
}

test "a ragdoll draws its body where the model is drawn, its joints' ranges once it is limp, and nothing without its layer or its model" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(3);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    var builder = Builder.init(allocator);
    defer builder.deinit();
    var input = builder_mod.Input{ .world = &stage.world, .physics = stage.simulation, .toggles = .{ .bodies = true }, .view = frontView(), .models = &stage.library };
    const stands = try builder.build(&batch, input);
    try expectEqual(@as(u32, 16), stands.shapes);
    // From the soles to the crown, and as wide as the arms hang.
    const upright = Bounds.of(&batch);
    try expect(upright.min[1] > -0.05 and upright.min[1] < 0.1 and upright.max[1] > 1.6 and upright.max[1] < 1.95);
    try expect(hasColor(&batch, body_draw.left_color) and hasColor(&batch, body_draw.right_color));
    try expect(!hasColor(&batch, body_draw.bend_color));

    stage.ragdoll().fall();
    stage.run(180);
    batch.reset();
    _ = try builder.build(&batch, input);
    // It lies, and the drawing lies with it.
    try expect(Bounds.of(&batch).max[1] < 0.9);
    try expect(hasColor(&batch, body_draw.bend_color));

    for ([_]Toggles{ .{ .frustum = true }, .{ .bodies = true } }, [_]bool{ true, false }) |toggles, models| {
        batch.reset();
        input.toggles = toggles;
        input.models = if (models) &stage.library else null;
        _ = try builder.build(&batch, input);
        try expect(batch.isEmpty());
    }
}

test "a motor ring faces the camera and stays a few pixels wide however far the doll stands (the live check's finding)" {
    var scene = Scene.init();
    defer scene.deinit();
    // One jointed part under a root: one ring, at (0, 1, 0).
    const root = try scene.spawn("Doll", math.vec3(0, 0, 0));
    const arm = try scene.spawn("Arm", math.vec3(0, 1, 0));
    try scene.world.setParent(arm, root);
    try scene.world.setComponent(arm, RigidBody, .{});
    try scene.world.setComponent(arm, components.Joint, .{ .kind = .hinge });
    try scene.world.setComponent(root, components.ActiveRagdoll, .{});
    // Seen from the front, a ring lying flat would be a sliver; facing the
    // camera it is a circle, here 20 m / 600 px = 3.3 cm a pixel, so at
    // least 5 px (17 cm) in radius.
    const stats = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 1), stats.shapes);
    const bounds = Bounds.of(&scene.batch);
    try expect(bounds.max[1] - bounds.min[1] > 0.3);
    try expect(bounds.max[0] - bounds.min[0] > 0.3);
    try expectApproxEqAbs(@as(f32, 1), (bounds.max[1] + bounds.min[1]) * 0.5, 0.02);
}

test "a hand that holds something draws its grip line in the motors layer" {
    var scene = Scene.init();
    defer scene.deinit();
    const hand = try scene.spawn("Hand", math.vec3(-2, 1, 0));
    const crate = try scene.spawn("Crate", math.vec3(3, 1, 0));
    try scene.world.setComponent(hand, components.Grab, .{ .grab = true });
    const empty = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 0), empty.shapes);
    const grip = scene.world.getComponentMut(hand, components.Grab).?;
    grip.held = true;
    grip.holding = crate;
    const holding = try scene.draw(.{ .motors = true }, frontView());
    try expectEqual(@as(u32, 1), holding.shapes);
    const bounds = Bounds.of(&scene.batch);
    try expectApproxEqAbs(@as(f32, -2), bounds.min[0], 0.01);
    try expectApproxEqAbs(@as(f32, 3), bounds.max[0], 0.01);
}

test "a rope draws its anchor and a line per link from the hook down to what it holds, in the ropes layer" {
    var scene = Scene.init();
    defer scene.deinit();
    const crate = try scene.spawn("Crate", math.vec3(0, 3, 0));
    try scene.world.setComponent(crate, RigidBody, .{ .mass = 5 });
    try scene.world.setComponent(crate, Collider, .{ .size = math.vec3(0.2, 0.2, 0.2) });
    const hook = try scene.spawn("Hook", math.vec3(0, 6, 0));
    try scene.world.setComponent(hook, components.Rope, .{ .target = crate, .length = 3, .segments = 6 });
    // Not built yet (a stopped scene): the anchor and a dashed grey line to
    // where it will hold the crate — a cross alone was lost against the hook
    // in the live check.
    const unbuilt = try scene.draw(.{ .ropes = true }, frontView());
    try expectEqual(@as(u32, 1), unbuilt.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.inert_color));
    try expect(Bounds.of(&scene.batch).min[1] < 3.5);

    // Built as Play builds it: six links hang from the hook toward the crate.
    var state = ropes_mod.State.init(allocator);
    defer state.deinit();
    ropes_mod.beforeSync(&state, &scene.world, physics.fixed_dt);
    try expect(scene.world.getComponent(hook, components.Rope).?.built);
    const built = try scene.draw(.{ .ropes = true }, frontView());
    try expectEqual(@as(u32, 7), built.shapes);
    try expect(onlyColor(&scene.batch, builder_mod.rope_color));
    const bounds = Bounds.of(&scene.batch);
    try expect(bounds.max[1] > 5.8 and bounds.max[1] < 6.3);
    try expect(bounds.min[1] > 2.7 and bounds.min[1] < 3.4);
    // Off in the toggles: nothing.
    _ = try scene.draw(.{ .colliders = false, .motors = true }, frontView());
    try expect(scene.batch.isEmpty());
}
